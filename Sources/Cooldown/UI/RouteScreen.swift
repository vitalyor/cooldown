import CooldownFilterCore
import Combine
import SwiftUI

/// The VPN guard in the main window: where the agents go out now, what is held and why, and the
/// few things to do about it. Opened from the shield in the header or a banner on the limits.
struct RouteScreen: View {
    @Binding var screen: Screen
    var render = false
    @ObservedObject private var route = RouteGuard.shared
    @State private var now = Date()
    @State private var copied: String?
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            BackBar(title: L("Защита VPN")) { screen = .home }
            if render { content } else { ScrollView(.vertical, showsIndicators: false) { content } }
        }
        .padding(14)
        .frame(maxHeight: render ? nil : .infinity, alignment: .top)
        .onReceive(tick) { now = $0 }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            hero
            GuardSetupBanner()
            ExitQuestion()
            SectionTitle(text: L("Агенты"))
            Well(padding: 12) {
                ForEach(Array(services.enumerated()), id: \.element) { index, service in
                    if index > 0 { Divider().opacity(0.5) }
                    agentRow(service)
                }
            }
            if !Freezer.shared.frozenNames.isEmpty {
                SectionTitle(text: L("Сейчас на паузе"))
                Well(padding: 12) {
                    ForEach(Freezer.shared.frozenNames, id: \.self) { name in
                        Label(name, systemImage: "pause.circle.fill").font(.callout).foregroundStyle(Theme.signal)
                    }
                    Footnote(text: L("Ничего не закрыто и не потеряно: приложения продолжат с того же места, когда VPN снова заработает."))
                }
            }
            if overall != .off, let note = route.timeZoneNote {
                SectionTitle(text: L("Часовой пояс"))
                Well(padding: 12) {
                    Note(symbol: "clock.badge.exclamationmark", text: note, color: Theme.amber)
                    TimeZoneButtons(target: route.timeZoneTarget)
                }
            }
            Button(L("Настройки защиты")) { SettingsWindow.shared.show(.vpn) }
                .buttonStyle(.link).font(.callout)
                .padding(.leading, 4)
        }
        .padding(.bottom, 16)
    }

    private var services: [GuardService] { GuardService.allCases.filter { ProviderID.shown.contains($0.provider) } }
    /// Switched off in Settings while this screen is open: nothing is guarded, whatever the last readings said.
    private func look(_ service: GuardService) -> RouteLook { Settings.guardEnabled ? route.look(service) : .off }
    private var overall: RouteLook { Settings.guardEnabled ? route.overall : .off }
    private var paused: Date? { Settings.guardPausedUntil.flatMap { $0 > now ? $0 : nil } }

    // MARK: The state at a glance

    private var hero: some View {
        let look = overall
        let state = heroState(look)
        let exits = route.exits
        return Well {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(state.color.opacity(0.16))
                    Image(systemName: state.symbol)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(state.color)
                        .symbolEffect(.pulse, options: .repeating, isActive: state.color == Theme.signal && !render)
                }
                .frame(width: 56, height: 56)
                .shadow(color: state.color.opacity(0.35), radius: 10)
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.title).font(.system(size: 17, weight: .semibold))
                    Text(state.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if paused == nil, look != .off, let at = route.checkedAt {
                        Text(L("Проверено %@ назад", Format.duration(max(1, now.timeIntervalSince(at)))))
                            .font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                    }
                }
            }
            if paused == nil, look != .off {
                if look == .held {
                    if let exit = services.first(where: { self.look($0) == .held }).flatMap({ route.holdReason($0).exit }) {
                        exitPlate(exit, held: !route.answerOnly)
                    }
                } else if exits.count == 1, let exit = exits.first {
                    exitPlate(exit, held: false)
                } else if exits.count > 1 {
                    Note(symbol: "arrow.triangle.branch", text: L("Агенты выходят через разные адреса — по каждому ниже."))
                }
            }
            if Settings.guardEnabled { HStack(spacing: 8) {
                if paused != nil {
                    Button(L("Включить снова")) { route.pause(nil) }.buttonStyle(.glassProminent).tint(Theme.mint)
                } else {
                    Button(route.checking ? L("Проверяю…") : L("Проверить сейчас")) { Task { await route.round() } }
                        .buttonStyle(.glass).disabled(route.checking)
                    Button(L("Выключить на час")) { route.pause(3600) }.buttonStyle(.glass)
                }
                Spacer(minLength: 0)
            }
            .font(.callout) }
        }
    }

    private struct HeroState { let symbol: String; let color: Color; let title: String; let detail: String }

    private func heroState(_ look: RouteLook) -> HeroState {
        if let paused {
            return HeroState(symbol: "shield.slash.fill", color: Theme.amber, title: L("Защита выключена до %@", Format.clock(paused)),
                             detail: L("Агенты работают без проверки VPN."))
        }
        let held = services.filter { self.look($0) == .held }.map { route.holdReason($0).line($0.name) }
        switch look {
        case .off:
            if Settings.guardUndecided {
                return HeroState(symbol: "exclamationmark.shield", color: Theme.amber, title: L("Защита VPN не включена"),
                                 detail: L("Без неё запрос агента может уйти мимо VPN, если тот отвалится или ещё не подключился."))
            }
            if !Settings.guardEnabled {
                return HeroState(symbol: "shield.slash", color: .secondary, title: L("Защита VPN выключена"),
                                 detail: L("Включить её можно в настройках защиты."))
            }
            return HeroState(symbol: "shield.slash", color: .secondary, title: L("Агенты не защищены"),
                             detail: L("Защита выключена для каждого агента. Включить можно в настройках."))
        case .waiting:
            return HeroState(symbol: "shield", color: .secondary, title: L("Проверяю VPN…"),
                             detail: L("Обычно это меньше секунды."))
        case .ok:
            return HeroState(symbol: "checkmark.shield.fill", color: Theme.mint, title: L("VPN работает"),
                             detail: L("Агенты выходят в сеть через VPN."))
        case .unsure:
            return HeroState(symbol: "questionmark.diamond.fill", color: Theme.amber, title: L("VPN не проверен"),
                             detail: L("Сервис не ответил. Cooldown проверит ещё раз через несколько секунд."))
        case .terminalOnly:
            return HeroState(symbol: "exclamationmark.shield.fill", color: Theme.amber, title: L("Агенты в Терминале на паузе"),
                             detail: L("Приложения работают через VPN, а программы в Терминале идут мимо него. Включите в приложении VPN режим для всего трафика (TUN) или задайте в Терминале HTTPS_PROXY."))
        case .held where route.answerOnly:
            return HeroState(symbol: "exclamationmark.shield.fill", color: Theme.amber, title: L("Новый адрес VPN"),
                             detail: L("Работа на паузе, пока вы не ответите ниже."))
        case .held where route.offlineOnly:
            // Offline every check fails: not a route past the VPN, and nothing can leave anyway.
            return HeroState(symbol: "wifi.slash", color: Theme.amber, title: L("Нет сети"),
                             detail: L("Агенты подождут. Когда сеть вернётся, Cooldown проверит VPN, и всё продолжится."))
        case .held:
            return HeroState(symbol: "exclamationmark.shield.fill", color: Theme.signal, title: L("Работа на паузе"),
                             detail: (held + [L("Всё продолжится само, когда VPN снова заработает.")]).joined(separator: "\n"))
        }
    }

    /// The country and address everything goes out through, big enough to read at a glance.
    private func exitPlate(_ exit: RouteExit, held: Bool) -> some View {
        let name = GuardService.allCases.lazy.compactMap { RouteGuard.exitName($0, exit.ip) }.first
        return HStack(spacing: 12) {
            Text(exit.flag).font(.system(size: 30))
            VStack(alignment: .leading, spacing: 2) {
                Text(exit.countryName).font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(held ? Theme.signal : .primary)
                HStack(spacing: 6) {
                    Text(exit.ip).font(.callout.monospacedDigit()).textSelection(.enabled)
                    if let name { Text("· " + name).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                }
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            copyButton(exit.ip)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
    }

    private func copyButton(_ ip: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ip, forType: .string)
            copied = ip
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == ip { copied = nil } }
        } label: {
            Image(systemName: copied == ip ? "checkmark" : "doc.on.doc").frame(width: 22, height: 22)
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .help(L("Скопировать адрес"))
        .accessibilityLabel(L("Скопировать адрес"))
    }

    // MARK: Each agent

    private func agentRow(_ service: GuardService) -> some View {
        let look = self.look(service)
        let reading = route.readings[service]
        // Through a proxy the apps may leave elsewhere than the Terminal: two lines only then.
        let app = reading.flatMap { $0.proxied && $0.appExit?.ip != $0.exit?.ip ? $0.appExit : nil }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle().fill(Theme.tint(for: service.provider)).frame(width: 8, height: 8)
                Text(service.name).font(.system(size: 13.5, weight: .semibold))
                Spacer(minLength: 0)
                chip(look, asks: { if look == .held, case .newAddress = route.holdReason(service) { return true }; return false }())
            }
            if look != .off, let exit = reading?.exit {
                exitLine(exit, service, prefix: app != nil ? L("Терминал:") : nil)
            }
            if look != .off, let app {
                exitLine(app, service, prefix: L("Приложение:"))
            }
        }
        .padding(.vertical, 2)
    }

    private func exitLine(_ exit: RouteExit, _ service: GuardService, prefix: String?) -> some View {
        let name = RouteGuard.exitName(service, exit.ip)
        return HStack(spacing: 5) {
            if let prefix { Text(prefix).foregroundStyle(.secondary) }
            Text(exit.flag)
            Text(exit.countryName)
            Text("·").foregroundStyle(.tertiary)
            Text(name ?? exit.ip).monospacedDigit().lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.leading, 16)
    }

    private func chip(_ look: RouteLook, asks: Bool = false) -> some View {
        let (text, color): (String, Color) = {
            if paused != nil, look != .off { return (L("без проверки"), Theme.amberText) }
            if asks { return (L("ждёт ответа"), Theme.amberText) }
            switch look {
            case .off: return (L("не защищён"), .secondary)
            case .waiting: return (L("проверяю…"), .secondary)
            case .ok: return (L("в порядке"), Theme.mintText)
            case .unsure: return (L("не проверен"), Theme.amberText)
            case .terminalOnly: return (L("Терминал на паузе"), Theme.amberText)
            case .held: return (L("на паузе"), Theme.signal)
            }
        }()
        // A word on a pale capsule: amber and mint in their text shades, readable in light mode.
        return Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.14)))
    }
}

/// A VPN address Cooldown has not seen: whose it is, with the three answers. In the window and in
/// the setup (where the very first address is asked about).
struct ExitQuestion: View {
    @ObservedObject private var route = RouteGuard.shared

    private var newExits: [(service: GuardService, exit: RouteExit)] {
        route.pending.values.filter { GuardService.watched.contains($0.service) }
            .sorted { ($0.service.rawValue, $0.exit.ip) < ($1.service.rawValue, $1.exit.ip) }
    }

    @ViewBuilder private func exitAnswers(_ key: String) -> some View {
        Button(L("Да, запомнить")) { route.answerExit(.remember, key: key) }.buttonStyle(ToastButton.main(Theme.mint))
        Button(L("Разрешить, не запоминая")) { route.answerExit(.once, key: key) }.buttonStyle(ToastButton.plain)
        Button(L("Нет, запретить")) { route.answerExit(.refuse, key: key) }.buttonStyle(ToastButton.plain)
    }

    var body: some View {
        if !newExits.isEmpty { question }
    }

    private var question: some View {
        let key = route.pendingKey
        let first = route.asksFirstExit
        return Well(padding: 12) {
            Label(first ? L("Это адрес вашего VPN?") : Settings.guardHoldNew ? L("Это ваш VPN?") : L("Новый адрес VPN"),
                  systemImage: "arrow.triangle.swap").font(.system(size: 14, weight: .semibold))
            ForEach(Array(Set(newExits.map(\.exit.ip))).sorted(), id: \.self) { ip in
                let items = newExits.filter { $0.exit.ip == ip }
                if let exit = items.first?.exit {
                    HStack(spacing: 5) {
                        Text(items.map(\.service.name).joined(separator: ", ")).fontWeight(.medium)
                        Text(exit.flag)
                        Text(exit.countryName)
                        Text("·").foregroundStyle(.tertiary)
                        Text(ip).monospacedDigit()
                    }
                    .font(.callout)
                }
            }
            Footnote(text: first ? RouteGuard.firstExitQuestion
                     : Settings.guardHoldNew ? L("Страна разрешена, но адрес новый. Работа на паузе, пока вы не ответите: запомните его, если это ваш VPN.")
                     : L("Работа не остановлена: страна разрешена. Запомните адрес, если это ваш VPN."))
            // Three answers side by side when they fit; one under the other in longer languages.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { exitAnswers(key) }
                VStack(alignment: .leading, spacing: 8) { exitAnswers(key) }
            }
            .font(.callout)
        }
    }
}

/// The shield in the header: the VPN country's flag while all is well, a red shield while work is
/// held. With the guard switched on, or still not decided on (an amber crossed-out shield then).
struct GuardButton: View {
    @ObservedObject private var route = RouteGuard.shared
    @AppStorage(SettingsKey.guardEnabled) private var enabled = false
    @AppStorage(SettingsKey.guardDecided) private var decided = false
    @Binding var screen: Screen

    var body: some View {
        if enabled || Settings.guardEnabled {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                let paused = Settings.guardPaused(context.date)
                let offline = route.offlineOnly
                let asks = route.answerOnly
                let look = route.overall
                let exits = route.exits
                Button { screen = .route } label: {
                    ZStack {
                        if !paused, look == .ok, exits.count == 1, let exit = exits.first {
                            // The badge stays inside the round button: the glass clips anything past its edge.
                            Text(exit.flag).font(.system(size: 16))
                                .frame(width: 32, height: 32)
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 10, weight: .bold))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Theme.mint)
                                        .padding(4)
                                }
                        } else {
                            Image(systemName: offline ? "wifi.slash" : symbol(look, paused: paused))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(offline || asks ? Theme.amber : color(look, paused: paused))
                                .symbolEffect(.pulse, options: .repeating, isActive: look == .held && !paused && !offline)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .help(offline ? L("Нет сети: агенты подождут") : asks ? L("Новый адрес VPN: ждёт вашего ответа") : help(look, paused: paused, exits: exits))
                .accessibilityLabel(L("Защита VPN"))
            }
        } else if !decided {
            Button { screen = .route } label: {
                Image(systemName: "exclamationmark.shield")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.amber)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .help(L("Защита VPN не включена"))
            .accessibilityLabel(L("Защита VPN не включена"))
        }
    }

    private func symbol(_ look: RouteLook, paused: Bool) -> String {
        if paused { return "shield.slash" }
        switch look {
        case .off: return "shield.slash"
        case .waiting: return "shield"
        case .ok: return "checkmark.shield.fill"
        case .unsure: return "questionmark.diamond"
        case .terminalOnly, .held: return "exclamationmark.shield.fill"
        }
    }

    private func color(_ look: RouteLook, paused: Bool) -> Color {
        if paused { return Theme.amber }
        switch look {
        case .off, .waiting: return .secondary
        case .ok: return Theme.mint
        case .unsure, .terminalOnly: return Theme.amber
        case .held: return Theme.signal
        }
    }

    private func help(_ look: RouteLook, paused: Bool, exits: [RouteExit]) -> String {
        if paused { return L("Защита VPN выключена на время") }
        let place = exits.map { "\($0.countryName), \($0.ip)" }.joined(separator: "; ")
        switch look {
        case .held: return L("Защита VPN: работа на паузе")
        case .ok: return place.isEmpty ? L("Защита VPN: всё в порядке") : L("Защита VPN: %@", place)
        default: return L("Защита VPN")
        }
    }
}

/// On the limits, while the VPN guard is neither on nor declined: the question, with both answers.
struct GuardSetupBanner: View {
    @AppStorage(SettingsKey.guardEnabled) private var enabled = false
    @AppStorage(SettingsKey.guardDecided) private var decided = false

    var body: some View {
        if !enabled && !decided {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Theme.amber)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Защита VPN не включена")).font(.system(size: 13.5, weight: .semibold))
                        Text(L("Заходите в Claude или ChatGPT через VPN? Включите защиту: если VPN отвалится, агенты подождут, а не уйдут мимо него."))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 8) {
                    Button(L("Включить защиту")) { GuardOnboarding.turnOn() }
                        .buttonStyle(.glassProminent).tint(Theme.amber)
                    Button(L("Мне не нужен VPN")) { GuardOnboarding.notNeeded() }
                        .buttonStyle(.glass)
                }
                .controlSize(.small)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.amber.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.amber.opacity(0.3), lineWidth: 1))
        }
    }
}

/// On the limits of an agent whose work is held: why, in one line, and the way to the details.
struct RouteBanner: View {
    let provider: ProviderID
    @Binding var screen: Screen
    @ObservedObject private var route = RouteGuard.shared

    var body: some View {
        let service = GuardService.of(provider)
        let look = route.look(service)
        if Settings.guardEnabled, !Settings.guardPaused(Date()), look == .held || look == .terminalOnly {
            let reason = route.holdReason(service)
            let held = look == .held && !route.offlineOnly && !route.answerOnly
            Button { screen = .route } label: {
                HStack(spacing: 10) {
                    Image(systemName: look == .held && route.offlineOnly ? "wifi.slash" : "exclamationmark.shield.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(held ? Theme.signal : Theme.amber)
                        .symbolEffect(.pulse, options: .repeating, isActive: held)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(look == .held ? L("%@ на паузе", provider.displayName) : L("%@ в Терминале на паузе", provider.displayName))
                            .font(.system(size: 13.5, weight: .semibold))
                        Text({ () -> String in
                            switch reason {
                            case .bypass(let exit): return L("Сервис видит вас в стране %@ %@ — без VPN.", exit.flag, exit.countryName)
                            case .refused(let exit): return L("Адрес %@ запрещён в настройках защиты.", exit.ip)
                            case .newAddress(let exit): return L("Новый адрес %@ %@ — это ваш VPN? Ответьте здесь.", exit.flag, exit.ip)
                            case .unanswered: return route.isOnline ? L("Не удалось проверить VPN.") : L("Нет сети — агенты подождут.")
                            }
                        }())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill((held ? Theme.signal : Theme.amber).opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder((held ? Theme.signal : Theme.amber).opacity(0.3), lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

/// On the limits, while Codex waits for Cooldown's hooks to be trusted: nothing else says so.
struct HookTrustBanner: View {
    let provider: ProviderID
    @ObservedObject private var trust = HookTrust.shared

    var body: some View {
        if provider == .codex, trust.waiting > 0 {
            Well(padding: 12) {
                Note(symbol: "exclamationmark.shield.fill", text: L("Codex ждёт, пока вы подтвердите хуки Cooldown. До этого не работают карточки с разрешениями и проверка VPN перед сообщением."), color: Theme.amber)
                Button(L("Показать, как")) { SetupWindow.shared.show() }.buttonStyle(.glassProminent).tint(Theme.amber).controlSize(.small)
            }
        }
    }
}
