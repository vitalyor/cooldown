import CooldownFilterCore
import Combine
import SwiftUI

/// Settings → VPN guard: what it is for, what it does now, and the few choices it needs.
struct GuardPane: View {
    @ObservedObject private var route = RouteGuard.shared
    @AppStorage(SettingsKey.guardEnabled) private var enabled = false
    @AppStorage(SettingsKey.guardFreeze) private var freeze = true
    @AppStorage(SettingsKey.guardFreezeTerminal) private var freezeTerminal = false
    @AppStorage(SettingsKey.guardTimeZoneCard) private var timeZoneCard = true
    @AppStorage(SettingsKey.guardForbidden) private var forbidden = Settings.guardForbiddenDefault
    @State private var problem: String?
    /// The rarely needed options, folded away.
    @State private var more = false
    @State private var claudeVersion: String?
    @State private var now = Date()
    private let tick = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        Section {
            OptionToggle(title: L("Защита от работы без VPN"),
                         detail: L("Claude, Codex и другие сервисы блокируют аккаунты, которыми пользуются из неподдерживаемых стран. Если VPN отвалился, Cooldown не даст агентам отправить запрос с вашего настоящего адреса."),
                         isOn: Binding(get: { enabled }, set: { problem = RouteGuard.setEnabled($0) }))
            if let problem { Note(symbol: "exclamationmark.triangle.fill", text: problem, color: Theme.amber).font(.caption) }
        }
        if !enabled || more {
        Section {
            GuardDiagram()
            VStack(alignment: .leading, spacing: 8) {
                Note(symbol: "magnifyingglass", text: L("Каждые несколько секунд Cooldown спрашивает Anthropic, OpenAI и Google, из какой страны они вас видят. Тем же путём, что и агенты, поэтому VPN может быть включён и на Mac, и на роутере."), color: Theme.mint)
                Note(symbol: "pause.circle", text: L("Если VPN отвалился, Claude Code и Codex не отправляют ваши сообщения, а приложения агентов замирают. Ничего не закрывается и не теряется."), color: Theme.amber)
                Note(symbol: "play.circle", text: L("Когда VPN вернётся, всё продолжится само с того же места."), color: Theme.mint)
                Note(symbol: "lock", text: L("Проверка анонимная: без вашего аккаунта и не через сервер Cooldown. Пока VPN не работает, Cooldown и сам не обращается к этим сервисам."), color: .secondary)
            }
            .font(.callout)
        } header: { Text(L("Как это работает")) }
        }
        if enabled {
            Section {
                ForEach(GuardService.allCases.filter { ProviderID.shown.contains($0.provider) }, id: \.self) { service in
                    LabeledContent(service.name) {
                        HStack(spacing: 10) {
                            status(service)
                            // The guard for this agent alone (on by default).
                            Toggle("", isOn: Binding(get: { !service.off }, set: { route.setOff(service, !$0) }))
                                .labelsHidden()
                                .settingsSwitch(bare: true)
                                .controlSize(.mini)
                                .help(L("Защита для %@", service.name))
                                .accessibilityLabel(L("Защита для %@", service.name))
                        }
                    }
                }
                if let note = route.timeZoneNote {
                    Note(symbol: "clock.badge.exclamationmark", text: note, color: Theme.amber).font(.caption)
                }
                if route.timeZoneTarget != nil || TimeZoneSwitch.saved != nil {
                    TimeZoneButtons(target: route.timeZoneTarget)
                }
                HStack {
                    if let until = Settings.guardPausedUntil, until > now {
                        Text(L("Защита выключена до %@", Format.clock(until))).font(.caption).foregroundStyle(Theme.amberText)
                        Spacer()
                        Button(L("Включить снова")) { RouteGuard.shared.pause(nil) }
                    } else {
                        Button(L("Выключить на час")) { RouteGuard.shared.pause(3600) }
                        Spacer()
                        Button(route.checking ? L("Проверяю…") : L("Проверить сейчас")) { Task { await RouteGuard.shared.round() } }
                            .disabled(route.checking)
                    }
                }
            } header: { Text(L("Где вас видят сейчас")) }

            Section {
                OptionToggle(title: L("Ставить приложения на паузу"),
                             detail: L("Claude, ChatGPT (Codex) и Antigravity замирают, пока VPN не работает: ничего не закрывается и не теряется, ответ продолжится с того же места. Выключено — останавливаются только Claude Code и Codex."),
                             isOn: $freeze)
                    .onChange(of: freeze) { _, _ in RouteGuard.shared.enforce() }
                if freeze && more {
                    OptionToggle(title: L("И агентов в Терминале"),
                                 detail: L("Claude Code, Codex и Antigravity CLI, запущенные в Терминале, тоже замирают, даже посреди ответа. Терминал не реагирует, пока VPN не вернётся, потом всё продолжится. Выключено — они не замирают, но останавливаются перед следующим сообщением или шагом."),
                                 isOn: $freezeTerminal)
                        .onChange(of: freezeTerminal) { _, _ in RouteGuard.shared.enforce() }
                }
                OptionToggle(title: L("Новый адрес VPN — пауза до ответа"),
                             detail: L("Если VPN вывел в сеть через адрес, которого Cooldown ещё не видел, работа встаёт на паузу, пока вы не ответите на карточке: это ваш VPN или нет. Выключено — работа идёт, а карточка просто спрашивает. Выключите, если VPN меняет адрес при каждом подключении."),
                             isOn: Binding(get: { Settings.guardHoldNew }, set: {
                                 Settings.set($0, forKey: SettingsKey.guardHoldNew)
                                 RouteGuard.shared.writeHookFiles()
                                 Task { await RouteGuard.shared.round() }
                             }))
                if more {
                OptionToggle(title: L("Напоминать о часовом поясе"),
                             detail: L("Карточка, если пояс Mac не подходит к стране VPN; на ней можно отложить напоминание на час или день. Выключено — только пометка здесь, в настройках."),
                             isOn: $timeZoneCard)
                LabeledContent(L("Запрещённые страны")) {
                    TextField("", text: $forbidden)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 220)
                        .onSubmit { RouteGuard.shared.writeHookFiles(); Task { await RouteGuard.shared.round() } }
                        .onDisappear { RouteGuard.shared.writeHookFiles() }
                }
                }
                Button { withAnimation { more.toggle() } } label: {
                    Label(more ? L("Скрыть дополнительные параметры") : L("Все параметры защиты"),
                          systemImage: more ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
            } footer: {
                if more { Footnote(text: L("Коды стран через пробел (RU — Россия, BY — Беларусь, CN — Китай). Если сервис видит вас в одной из этих стран, работа встаёт на паузу.")) }
            }

            let exits = Settings.guardExits
            if more, !exits.isEmpty || !Settings.guardRefused.isEmpty {
                Section {
                    // One row per address: a VPN usually takes every service out through the same one.
                    ForEach(Set(exits.values.flatMap(\.keys)).sorted(), id: \.self) { ip in
                        let services = GuardService.allCases.filter { exits[$0.rawValue]?[ip] != nil }
                        ExitRow(services: services, ip: ip,
                                name: services.compactMap { exits[$0.rawValue]?[ip] }.first { !$0.isEmpty } ?? "", refused: false)
                            .id("exit-" + ip)
                    }
                    ForEach(Settings.guardRefused, id: \.self) { ip in
                        ExitRow(services: [], ip: ip, name: "", refused: true).id("refused-" + ip)
                    }
                } header: { Text(L("Адреса VPN")) } footer: {
                    Footnote(text: L("Через эти адреса агенты уже выходили в сеть. Когда появится новый адрес, Cooldown спросит, ваш ли это VPN. Имя помогает узнать сервер в карточке."))
                }
            }

            if more {
            Section {
                hookRow("Claude Code", AgentHooks.guardStatus(.claude), extra: claudeVersionNote)
                hookRow("Codex", AgentHooks.guardStatus(.codex),
                        extra: AgentHooks.guardStatus(.codex) != .on ? L("Codex включит проверку только после вашего одобрения. Как это сделать, показано в мастере настройки, шаг 3.") : nil)
                if case .needsTrust = AgentHooks.guardStatus(.codex) { Button(L("Показать, как")) { SetupWindow.shared.show() } }
                if AntigravityGuard.present {
                    hookRow("Antigravity", AntigravityGuard.status,
                            extra: L("Antigravity не обращается к модели, пока Google видит вас без VPN."))
                }
            } header: { Text(L("Проверка перед каждым сообщением")) } footer: {
                Footnote(text: L("Перед отправкой вашего сообщения агент спрашивает Cooldown, работает ли VPN (обычно меньше секунды). Если VPN отвалился посреди ответа, агент остановится перед следующим шагом. Проверка работает, даже когда Cooldown закрыт. В самих агентах она называется хуком (hook)."))
            }
            }
        }
        if !enabled || more { FilterSection() }
    }

    @ViewBuilder private func status(_ service: GuardService) -> some View {
        if service.off {
            Text(L("не проверяется")).foregroundStyle(.secondary)
        } else if let reading = route.readings[service], reading.at != .distantPast {
            let age = Format.duration(max(1, now.timeIntervalSince(reading.at)))
            switch reading.verdict {
            case .ok:
                let exit = reading.exit
                let name = exit.flatMap { RouteGuard.exitName(service, $0.ip) }
                Text(L("%@ · %@ · %@ назад", exit?.countryName ?? "", name ?? exit?.ip ?? "", age)).foregroundStyle(Theme.mintText)
            case .forbidden:
                Text(L("%@ — работа остановлена", reading.exit?.countryName ?? "")).foregroundStyle(Theme.signal)
            case .refused:
                Text(L("адрес %@ запрещён", reading.exit?.ip ?? "")).foregroundStyle(Theme.signal)
            case .unknown:
                Text(L("новый адрес %@ — ждёт ответа", reading.exit?.ip ?? "")).foregroundStyle(Theme.amberText)
            case .unchecked:
                Text(L("не удалось проверить")).foregroundStyle(Theme.amberText)
            }
        } else {
            Text(L("проверяю…")).foregroundStyle(.secondary)
        }
    }

    private var claudeVersionNote: String? {
        guard let claudeVersion else { return nil }
        // Before 2.1.295 a hook that runs out of time lets the prompt through.
        return GitHubUpdater.isNewer("2.1.295", than: claudeVersion)
            ? L("Claude Code %@ устарел: при сбое проверки сообщение может уйти. Обновите его (claude update).", claudeVersion) : nil
    }

    @ViewBuilder private func hookRow(_ name: String, _ status: AgentHooks.Status, extra: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            LabeledContent(name) {
                switch status {
                case .on: Text(L("включена")).foregroundStyle(Theme.mintText)
                case .needsTrust: Text(L("ждёт одобрения")).foregroundStyle(Theme.amberText)
                case .off: Text(L("не установлена")).foregroundStyle(.secondary)
                }
            }
            if let extra { Footnote(text: extra) }
        }
        .task { if name == "Claude Code", claudeVersion == nil { claudeVersion = await RouteGuard.claudeVersion() } }
        .onReceive(tick) { now = $0 }
    }
}

private struct ExitRow: View {
    let services: [GuardService]
    let ip: String
    /// The name as saved; `name` is what the field shows while it is being edited.
    let saved: String
    @State private var name: String
    @FocusState private var editing: Bool
    let refused: Bool

    init(services: [GuardService], ip: String, name: String, refused: Bool) {
        self.services = services
        self.ip = ip
        self.saved = name
        _name = State(initialValue: name)
        self.refused = refused
    }

    /// Return, leaving the field or closing the pane all keep the name.
    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != saved.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        // Forgotten meanwhile (the row goes away then): a rename must not bring the address back.
        let exits = Settings.guardExits
        for service in services where exits[service.rawValue]?[ip] != nil {
            RouteGuard.shared.rename(service, ip: ip, to: trimmed)
        }
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(ip).font(.callout.monospacedDigit())
                Text(refused ? L("запрещён") : services.map(\.name).joined(separator: ", ")).font(.caption).foregroundStyle(refused ? Theme.signal : .secondary)
            }
            Spacer()
            if !refused {
                TextField("", text: $name, prompt: Text(L("Имя, например США-1")))
                    .labelsHidden()
                    .lineLimit(1)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 170)
                    .focused($editing)
                    .onSubmit(save)
                    .onChange(of: editing) { _, now in if !now { save() } }
                    .onDisappear(perform: save)
                    // Renamed elsewhere (the same address on a card): show the new name unless it is being typed.
                    .onChange(of: saved) { _, new in if !editing { name = new } }
            }
            Button { (services.isEmpty ? [.anthropic] : services).forEach { RouteGuard.shared.forget($0, ip: ip) } } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(L("Забыть адрес"))
                .accessibilityLabel(L("Забыть адрес"))
        }
    }
}

/// "Put the VPN country's time zone" and "my zone back".
struct TimeZoneButtons: View {
    let target: String?
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if let target {
                    Button(L("Поставить пояс %@", target)) { act { try await TimeZoneSwitch.set(target) } }
                }
                Spacer()
                if let saved = TimeZoneSwitch.saved, saved != TimeZone.current.identifier {
                    Button(L("Вернуть мой пояс (%@)", saved)) { act { try await TimeZoneSwitch.restore() } }
                }
            }
            .disabled(busy)
            Footnote(text: problem ?? L("macOS попросит пароль администратора. Пока стоит пояс страны VPN, автоматический выбор пояса выключен; «Вернуть» включает его обратно."))
        }
    }

    private func act(_ work: @escaping () async throws -> Void) {
        busy = true
        problem = nil
        Task {
            do { try await work() } catch { problem = L("Не удалось сменить часовой пояс: %@", error.localizedDescription) }
            busy = false
        }
    }
}

/// The network filter: on and off, what macOS still waits for, and whether it works.
private struct FilterSection: View {
    @ObservedObject private var filter = TrafficFilter.shared
    @State private var now = Date()
    private let tick = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        Section {
            OptionToggle(title: L("Сетевой фильтр"),
                         detail: L("Необязательная дополнительная защита. Между проверками VPN проходит несколько секунд; фильтр закрывает и их. Каждое новое соединение с Claude, ChatGPT или Gemini ждёт свежей проверки VPN и уходит в сеть, только если VPN-защита его пропустила бы. Проверка не ответила — соединение обрывается, программа подключится снова. Новые соединения открываются примерно на секунду дольше."),
                         isOn: Binding(get: { [.on, .starting, .needsApproval].contains(filter.status) }, set: { filter.setEnabled($0) }))
                .disabled(filter.status == .missing || filter.status == .starting)
            switch filter.status {
            case .missing:
                Note(symbol: "info.circle", text: L("Эта копия Cooldown собрана без сетевого фильтра. Он есть в версии, скачанной с GitHub."), color: .secondary).font(.caption)
            case .starting:
                Note(symbol: "hourglass", text: L("macOS спрашивает разрешение…"), color: Theme.amber).font(.caption)
            case .needsApproval:
                VStack(alignment: .leading, spacing: 6) {
                    Note(symbol: "hand.raised.fill", text: L("Ждёт разрешения в Системных настройках"), color: Theme.amber).font(.caption)
                    Footnote(text: L("1. Системные настройки → Основные → Объекты входа и расширения → Сетевые расширения: включите Cooldown. 2. Когда macOS спросит, разрешить ли Cooldown фильтровать сетевой трафик, нажмите «Разрешить»."))
                    Button(L("Открыть Системные настройки")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") { NSWorkspace.shared.open(url) }
                    }
                }
            case .on:
                switch filter.health {
                case .ok(let at):
                    Note(symbol: "checkmark.shield.fill", text: L("Работает: проверка прошла %@ назад", Format.duration(max(1, now.timeIntervalSince(at)))), color: Theme.mint).font(.caption)
                case .silent:
                    Note(symbol: "exclamationmark.triangle.fill", text: L("Фильтр не отвечает: Claude, ChatGPT и Gemini могут не выходить в сеть. Если интернет пропал, выключите фильтр."), color: Theme.signal).font(.caption)
                case .unknown:
                    Note(symbol: "checkmark.shield", text: L("Работает"), color: Theme.mint).font(.caption)
                }
            case .failed(let reason):
                Note(symbol: "exclamationmark.triangle.fill", text: L("Не удалось включить: %@", reason), color: Theme.signal).font(.caption)
            case .off:
                EmptyView()
            }
            if !filter.others.isEmpty {
                Note(symbol: "exclamationmark.triangle", text: L("Ещё работают: %@. Две такие программы сразу могут мешать друг другу; если интернет пропадёт, выключите фильтр здесь или в Системных настройках → Сеть → Фильтры.", filter.others.joined(separator: ", ")), color: Theme.amber).font(.caption)
            }
            if filter.status != .missing {
                Button(L("Удалить фильтр из macOS")) { filter.remove() }
            }
        } header: { Text(L("Дополнительно: сетевой фильтр")) } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Footnote(text: L("При включении macOS дважды попросит разрешение: так она поступает с любой программой, которая видит сетевые соединения. Фильтр смотрит только на соединения с Claude, ChatGPT и Gemini."))
                Footnote(text: L("Пропал интернет? Выключите переключатель выше — это действует сразу. Фильтр остаётся в macOS, пока вы не нажмёте «Удалить фильтр из macOS». Что фильтр сделал с каждым соединением, записано в журнале (Настройки → Дополнительно)."))
            }
        }
        .onReceive(tick) { now = $0 }
        .task { await filter.refresh() }
    }
}

/// Two drawn lines at the top of the pane: with the VPN Claude sees the VPN's country; without
/// it the agents wait. For someone who has never thought about where requests leave from.
private struct GuardDiagram: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 0) {
                node("laptopcomputer", L("Ваш Mac"), .secondary)
                arrow(Theme.mint)
                node("lock.shield.fill", "VPN", Theme.mint)
                arrow(Theme.mint)
                node("sparkle", "Claude", Theme.tint(for: .claude))
                bubble(L("Вижу: США"))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("С VPN: Mac, затем VPN, затем Claude. Claude видит вас в США."))
            HStack(spacing: 0) {
                node("laptopcomputer", L("Ваш Mac"), .secondary)
                arrow(Theme.signal, broken: true)
                node("shield.slash.fill", L("VPN отключился"), Theme.signal)
                arrow(Theme.amber)
                node("pause.circle.fill", L("Агенты ждут"), Theme.amber)
                Text(L("…и продолжат, когда VPN вернётся")).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 6)
                    .padding(.bottom, 20)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("VPN отключился: агенты ждут и продолжат, когда VPN вернётся."))
        }
        .padding(.vertical, 6)
    }

    private func node(_ symbol: String, _ title: String, _ color: Color) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 38, height: 38)
                .background(Circle().fill(color.opacity(0.14)))
            Text(title).font(.caption).multilineTextAlignment(.center).lineLimit(2)
                .frame(height: 30, alignment: .top)
        }
        .frame(width: 76)
    }

    private func arrow(_ color: Color, broken: Bool = false) -> some View {
        ZStack {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 26, y: 1))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: broken ? [3, 4] : []))
            .frame(width: 26, height: 2)
            Image(systemName: broken ? "xmark" : "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(color)
                .offset(x: broken ? 0 : 11)
        }
        .frame(width: 30)
        // Level with the circles, not with the whole node and its caption.
        .padding(.bottom, 34)
    }

    private func bubble(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.mintText)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.mint.opacity(0.14)))
            .padding(.leading, 6)
            .padding(.bottom, 34)
    }
}
