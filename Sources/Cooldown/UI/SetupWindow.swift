import ApplicationServices
import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UserNotifications

/// The guided setup: each agent's state with the one thing to do next, and written steps for
/// when that one thing doesn't work.
@MainActor
final class SetupWindow: NSObject, NSWindowDelegate {
    static let shared = SetupWindow()
    private var window: NSWindow?
    private var tourAfter = false

    func show() {
        if window == nil { window = make() }
        StatusController.shared?.close()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    var isOpen: Bool { window?.isVisible == true }

    private static let shownKey = "setupShown"
    /// The setup was gone through on this Mac (the question about the VPN answered).
    static var finished: Bool { UserDefaults.standard.bool(forKey: shownKey) }

    /// On a new install, always: which agents are ready says nothing about the VPN, the signals and
    /// the permissions. Closed without an answer about the VPN, it comes back at the next launch.
    func showOnFirstRun() {
        guard !DemoController.shared.active else { return }
        guard !Self.finished else {
            Task { await AgentSetup.shared.refresh() }
            TourWindow.shared.showIfNew()
            return
        }
        // The tour follows when this window closes: one window at a time.
        tourAfter = true
        show()
    }

    /// Pictures (`--setup-snapshot <file> <kind>`): made-up states, in the pictures' own settings.
    static func showSample(_ kind: String) {
        guard !kind.isEmpty else { return }
        if kind == "undecided" {
            RouteGuard.shared.showcase()
            Settings.testDefaults?.removePersistentDomain(forName: RouteGuard.pictureSuite)
            RouteGuard.holdsUntilDecision = true
        } else {
            RouteGuard.shared.showSample(kind)
            if kind == "first" {
                RouteGuard.shared.showSample("new")
                Settings.guardExits = [:]
            }
        }
        HookTrust.sample = kind == "undecided" ? nil : 7
    }

    func make(onScreen: Bool = true, height: CGFloat = 720) -> NSWindow {
        let controller = NSHostingController(rootView: SetupView(height: height))
        let window = onScreen ? NSWindow(contentViewController: controller) : PictureWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.title = L("Настройка Cooldown")
        window.titlebarAppearsTransparent = true
        window.setContentSize(NSSize(width: 620, height: height))
        window.isReleasedWhenClosed = false
        if onScreen { window.center() }
        window.delegate = self
        return window
    }

    func windowDidBecomeKey(_ notification: Notification) { Task { await AgentSetup.shared.refresh() } }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        DispatchQueue.main.async {
            AppWindows.leftClosed(closing)
            // Let the content go, so its permission checks stop with the window.
            if let closing, closing === self.window, !closing.isVisible {
                self.window = nil
                if !Settings.guardUndecided { UserDefaults.standard.set(true, forKey: Self.shownKey) }
                // Asked in the window until now; from here on a card asks.
                RouteGuard.shared.showExitCard(notify: false)
                if self.tourAfter { self.tourAfter = false; TourWindow.shared.showIfNew() }
            }
        }
    }
}

struct SetupView: View {
    var height: CGFloat = 720
    @ObservedObject private var setup = AgentSetup.shared
    @ObservedObject private var route = RouteGuard.shared
    @ObservedObject private var trust = HookTrust.shared
    @AppStorage(SettingsKey.guardEnabled, store: Settings.testDefaults) private var guardOn = false
    @AppStorage(SettingsKey.guardDecided, store: Settings.testDefaults) private var guardDecided = false
    @State private var copied = false
    @State private var checking = false

    private var undecided: Bool { !guardOn && !guardDecided }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("Настройка Cooldown")).font(.system(size: 26, weight: .bold, design: .rounded))
                        Text(L("Четыре шага, пара минут. Начните с первого: пока вы не ответите про VPN, Cooldown не обращается к Claude и ChatGPT."))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    GuardCard()
                    StepTitle(number: 2, text: L("Агенты"))
                    Footnote(text: L("Cooldown показывает лимиты тех агентов, которыми вы пользуетесь. Для лимитов Claude нужен Claude Code, даже если вы пишете в Claude Desktop. Ненужного агента можно пропустить."))
                    AgentCard(provider: .claude)
                    AgentCard(provider: .codex)
                    HooksCard()
                    PermissionsCard()
                    Well {
                        Label(L("Попросить нейросеть"), systemImage: "sparkles").font(.system(size: 14, weight: .semibold))
                        Footnote(text: L("Если вы пользуетесь Claude Code, Codex или другим помощником, который умеет выполнять команды, скопируйте текст и вставьте ему. Он сделает всё сам и объяснит каждый шаг."))
                        Button {
                            copy(SetupGuide.assistantPrompt())
                            copied = true
                        } label: {
                            Label(copied ? L("Скопировано") : L("Скопировать текст для нейросети"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        // The assistant's own requests must not be the ones that go out without the VPN.
                        .disabled(undecided)
                    }
                }
                .padding(24)
                .padding(.top, 12)
            }
            Divider()
            footer
        }
        .frame(width: 620, height: height)
        .task {
            await setup.refresh()
            // What the person does elsewhere (the VPN on, a hook trusted) shows here by itself.
            while !Task.isCancelled {
                trust.refresh()
                if ProviderID.agents.contains(where: { setup.agent($0).stage == .checking && RouteGuard.allows($0) }) { await setup.refresh() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            let left = left
            Label(left ?? L("Всё настроено"), systemImage: left == nil ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                .foregroundStyle(left == nil ? Theme.mintText : Theme.amberText)
                .font(.callout.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
                checking = true
                Task {
                    if guardOn { await route.checkNow() }
                    await setup.refresh()
                    checking = false
                }
            } label: {
                HStack(spacing: 6) {
                    if checking { ProgressView().controlSize(.small) }
                    Text(L("Проверить снова"))
                }
            }
            .disabled(checking || undecided)
            Button(L("Готово")) { NSApp.keyWindow?.close() }.buttonStyle(.glassProminent).disabled(undecided)
                .help(undecided ? L("Сначала ответьте на вопрос про VPN") : "")
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
    }

    /// The first thing still to do, in the order of the steps.
    private var left: String? {
        if undecided { return L("Осталось: ответить про VPN (шаг 1)") }
        if guardOn, GuardService.watched.contains(where: { !RouteGuard.allows($0.provider) }) {
            return route.pending.isEmpty ? L("Осталось: дождаться VPN (шаг 1)") : L("Осталось: подтвердить адрес VPN (шаг 1)")
        }
        if let provider = ProviderID.agents.first(where: { setup.needsHelp($0) }) { return L("Осталось: настроить %@ (шаг 2)", provider.toolName) }
        if trust.waiting > 0 { return L("Осталось: подтвердить хуки в Codex (шаг 3)") }
        return nil
    }
}

/// The numbered heading of a step.
private struct StepTitle: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            StepNumber(number: number)
            Text(text).font(.system(size: 16, weight: .semibold))
        }
    }
}

private struct StepNumber: View {
    let number: Int
    var body: some View {
        Text("\(number)").font(.caption.weight(.bold)).frame(width: 22, height: 22).background(Circle().fill(Color.primary.opacity(0.1)))
    }
}

/// One line of written instructions.
private struct StepRow<Extra: View>: View {
    let number: Int
    let text: String
    @ViewBuilder var extra: Extra

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StepNumber(number: number)
            VStack(alignment: .leading, spacing: 6) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                extra
            }
        }
    }
}

private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private struct AgentCard: View {
    let provider: ProviderID
    @ObservedObject private var setup = AgentSetup.shared
    @State private var showSteps = false
    @State private var code = ""

    private var agent: AgentSetup.Agent { setup.agent(provider) }
    private var isSkipped: Bool { setup.skipped.contains(provider) }
    @ObservedObject private var route = RouteGuard.shared
    /// Installing and signing in reach the service: not before the VPN step is done.
    private var locked: Bool { !RouteGuard.allows(provider) }

    var body: some View {
        Well {
            HStack(spacing: 10) {
                Circle().fill(Theme.tint(for: provider)).frame(width: 10, height: 10)
                Text(provider.toolName).font(.system(size: 16, weight: .semibold))
                Spacer()
                status
            }
            if isSkipped {
                Footnote(text: L("Вы отметили, что не пользуетесь %@: его вкладка и линия в строке меню скрыты.", provider.toolName))
                Button(L("Всё же настроить")) { setup.setSkipped(provider, false) }
            } else {
                if locked, agent.stage != .ready {
                    Note(symbol: "lock.fill", text: RouteGuard.awaitsDecision ? L("Сначала ответьте на вопрос про VPN выше.")
                         : L("Жду VPN. Как только адрес в шаге 1 будет подтверждён, можно продолжать."), color: Theme.amber)
                }
                action
                if !locked, let problem = agent.problem {
                    Note(symbol: "exclamationmark.triangle.fill", text: problem, color: Theme.amber)
                }
                if agent.stage != .ready && agent.stage != .checking {
                    DisclosureGroup(L("Не получается? Подробная инструкция"), isExpanded: $showSteps) { steps.padding(.top, 8) }
                    Button(L("Я не пользуюсь %@", provider.toolName)) { setup.setSkipped(provider, true) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: agent.problem) { _, problem in if problem != nil { showSteps = true } }
    }

    @ViewBuilder private var status: some View {
        switch agent.stage {
        case .ready: Label(L("Готово"), systemImage: "checkmark.circle.fill").foregroundStyle(Theme.mintText).font(.callout)
        case .checking: if !locked { ProgressView().controlSize(.small) }
        case .missing: Text(L("Не установлен")).foregroundStyle(.secondary).font(.callout)
        case .installing: Text(L("Устанавливается")).foregroundStyle(.secondary).font(.callout)
        case .signedOut: Text(L("Нужен вход")).foregroundStyle(Theme.amberText).font(.callout)
        case .signingIn: Text(L("Вход")).foregroundStyle(.secondary).font(.callout)
        }
    }

    @ViewBuilder private var action: some View {
        switch agent.stage {
        case .missing:
            Footnote(text: provider == .claude
                     ? L("Cooldown скачает официальную программу Anthropic в вашу домашнюю папку. Пароль не понадобится. Нужен платный тариф Claude: в бесплатный Claude Code не входит.")
                     : L("Cooldown скачает официальную программу OpenAI в вашу домашнюю папку. Пароль не понадобится."))
            Button(L("Установить %@", provider.toolName)) { setup.install(provider) }.buttonStyle(ToastButton.main(Theme.tint(for: provider))).disabled(locked)
        case .installing:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text(L("Скачиваю и устанавливаю, это займёт пару минут…")).foregroundStyle(.secondary) }
        case .signedOut:
            Footnote(text: L("Осталось войти в аккаунт. Откроется браузер: подтвердите вход и вернитесь сюда, остальное Cooldown сделает сам. Пароль Cooldown не видит."))
            Button(L("Войти в %@", provider.toolName)) { setup.signIn(provider) }.buttonStyle(ToastButton.main(Theme.tint(for: provider))).disabled(locked)
        case .signingIn:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text(L("Жду подтверждения в браузере…")).foregroundStyle(.secondary) }
            if let url = agent.loginURL {
                Link(L("Браузер не открылся? Открыть страницу входа"), destination: url).font(.callout)
            }
            if agent.asksForCode {
                Footnote(text: L("Если браузер показал код, вставьте его сюда:"))
                HStack {
                    TextField(L("Код из браузера"), text: $code).textFieldStyle(.roundedBorder)
                    Button(L("Отправить")) { setup.sendCode(code, to: provider); code = "" }.disabled(code.isEmpty)
                }
            }
            Button(L("Отмена")) { setup.cancelSignIn(provider) }
        case .ready:
            Footnote(text: L("Подключено. Лимиты появятся в Cooldown автоматически."))
        case .checking:
            EmptyView()
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(L("Сделать всё в Терминале")) { setup.openInTerminal(provider) }.disabled(locked)
            step(1, L("Откройте Терминал: нажмите ⌘ и Пробел, введите «Терминал» и нажмите Return."))
            step(2, L("Вставьте команду и нажмите Return. Она скачает официальную программу, пароль не нужен."), command: SetupGuide.install(provider))
            step(3, L("Если загрузка не удалась, включите VPN и повторите. Либо установите через Homebrew, если он у вас есть:"), command: SetupGuide.homebrew(provider))
            step(4, L("Войдите в аккаунт. Откроется браузер, подтвердите вход:"), command: SetupGuide.signIn(provider))
            step(5, L("Проверьте, что вход выполнен:"), command: SetupGuide.check(provider))
            step(6, L("Вернитесь сюда и нажмите «Проверить снова»."))
        }
        .font(.callout)
    }

    private func step(_ number: Int, _ text: String, command: String? = nil) -> some View {
        StepRow(number: number, text: text) { if let command { CommandRow(command: command) } }
    }
}

private struct CommandRow: View {
    let command: String
    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            Text(command).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button { copy(command); copied = true } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                .buttonStyle(.plain).help(L("Скопировать"))
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.07)))
    }
}

/// The VPN guard, first of all: a question that has to be answered, then what the services see.
private struct GuardCard: View {
    @AppStorage(SettingsKey.guardEnabled, store: Settings.testDefaults) private var enabled = false
    @AppStorage(SettingsKey.guardDecided, store: Settings.testDefaults) private var decided = false
    @ObservedObject private var route = RouteGuard.shared

    private var undecided: Bool { !enabled && !decided }

    var body: some View {
        Well {
            HStack {
                StepTitle(number: 1, text: L("Защита VPN"))
                Spacer()
                if enabled {
                    Label(L("Включена"), systemImage: "checkmark.circle.fill").foregroundStyle(Theme.mintText).font(.callout)
                } else if decided {
                    Text(L("Выключена")).foregroundStyle(.secondary).font(.callout)
                } else {
                    Label(L("Нужен ваш ответ"), systemImage: "exclamationmark.circle.fill").foregroundStyle(Theme.amberText).font(.callout)
                }
            }
            if undecided {
                Text(L("Вы заходите в Claude или ChatGPT через VPN?")).font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(L("Сервисы могут заблокировать аккаунт, если увидят вход из страны, где они не работают. Защита ставит агентов на паузу, когда VPN отвалился или ещё не подключился, и отпускает, когда он вернулся."))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("Да, включить защиту")) { GuardOnboarding.turnOn() }.buttonStyle(ToastButton.main(Theme.mint))
                    Button(L("Нет, VPN мне не нужен")) { GuardOnboarding.notNeeded() }.buttonStyle(ToastButton.plain)
                }
                .controlSize(.large)
                Footnote(text: L("Если без VPN эти сервисы у вас не открываются, отвечайте «Да»."))
            } else if enabled {
                state
                Button(L("Мне не нужен VPN")) { GuardOnboarding.notNeeded() }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            } else {
                Footnote(text: L("Cooldown не следит за тем, откуда вас видят сервисы. Если начнёте заходить через VPN, включите защиту."))
                Button(L("Включить защиту")) { GuardOnboarding.turnOn() }
            }
            Footnote(text: L("Защита снижает риск, но не обещает, что аккаунт не заблокируют: это решают сами сервисы. Cooldown не связан с Anthropic, OpenAI и Google."))
        }
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.amber, lineWidth: undecided ? 2 : 0))
    }

    /// What the services see now, and what to do about it.
    @ViewBuilder private var state: some View {
        let held = GuardService.watched.filter { !RouteGuard.allows($0.provider) }
        if !route.pending.isEmpty {
            ExitQuestion()
        } else if [.held, .terminalOnly].contains(route.overall), !held.isEmpty || route.overall == .held {
            ForEach(held, id: \.self) { service in
                Note(symbol: "pause.circle.fill", text: route.holdReason(service).line(service.name), color: Theme.amber)
            }
            Footnote(text: L("Агенты на паузе. Включите VPN: Cooldown заметит это сам и отпустит их."))
            Button(L("Проверить сейчас")) { Task { await route.checkNow() } }
        } else if route.overall == .ok || (held.isEmpty && !route.exits.isEmpty) {
            ForEach(route.exits, id: \.ip) { exit in
                Note(symbol: "checkmark.shield.fill", text: L("Сервисы видят вас здесь: %@ %@", exit.flag, exit.countryName), color: Theme.mint)
            }
            Footnote(text: L("Если VPN отвалится или сменит адрес, агенты подождут, а Cooldown покажет карточку."))
        } else {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text(L("Проверяю, откуда вас видят сервисы…")).foregroundStyle(.secondary) }
        }
    }
}

/// The agents' own signals: connecting them, and the approval Codex wants but does not ask for.
private struct HooksCard: View {
    @ObservedObject private var setup = AgentSetup.shared
    @ObservedObject private var trust = HookTrust.shared

    private var agents: [AgentHooks.Agent] {
        [(ProviderID.claude, AgentHooks.Agent.claude), (.codex, .codex)]
            .filter { !setup.skipped.contains($0.0) && setup.binary($0.0) != nil }.map(\.1)
    }

    var body: some View {
        Well {
            StepTitle(number: 3, text: L("Сигналы от агентов"))
            Footnote(text: L("Через них Claude Code и Codex сами сообщают, что закончили или ждут разрешения. Cooldown добавляет для этого в их настройки свои команды, их называют хуками. Чужие записи он не трогает."))
            if agents.isEmpty {
                Footnote(text: L("Появятся здесь, когда будет установлен хотя бы один агент."))
            }
            ForEach(agents, id: \.self) { HookRow(agent: $0, explains: false) }
            if trust.waiting > 0, !setup.skipped.contains(.codex) { CodexTrustSteps() }
        }
    }
}

/// How to approve Cooldown's hooks in Codex, step by step: the app does not ask by itself.
struct CodexTrustSteps: View {
    @ObservedObject private var trust = HookTrust.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Note(symbol: "exclamationmark.shield.fill", text: L("Codex ждёт вашего подтверждения. Сам он об этом не спросит, а без него сигналы и проверка VPN перед сообщением в Codex не работают."), color: Theme.amber)
            if CodexApp.url != nil {
                StepRow(number: 1, text: L("Откройте настройки приложения ChatGPT.")) {
                    Button(L("Открыть настройки ChatGPT")) { HookTrust.openCodexSettings() }.buttonStyle(ToastButton.main(Theme.amber))
                }
                StepRow(number: 2, text: L("Слева выберите «Хуки».")) { EmptyView() }
                StepRow(number: 3, text: L("Нажмите «Доверять» у каждой команды, где есть слово cooldown. Осталось: %@.", "\(trust.waiting)")) { sketch }
                StepRow(number: 4, text: L("Вернитесь сюда: Cooldown сам увидит, что всё подтверждено.")) { EmptyView() }
                Footnote(text: L("Не видно хуков Cooldown? Нажмите там «Перезагрузить хуки» или перезапустите ChatGPT. Если Codex у вас в Терминале, наберите в нём /hooks."))
            } else {
                StepRow(number: 1, text: L("Откройте Codex в Терминале и наберите:")) { CommandRow(command: "/hooks") }
                StepRow(number: 2, text: L("Подтвердите каждую команду, где есть слово cooldown. Осталось: %@.", "\(trust.waiting)")) { EmptyView() }
                StepRow(number: 3, text: L("Вернитесь сюда: Cooldown сам увидит, что всё подтверждено.")) { EmptyView() }
            }
        }
        .font(.callout)
        .padding(12)
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.amber.opacity(0.6), lineWidth: 1))
        .onAppear { trust.refresh() }
    }

    /// ChatGPT's hooks page, drawn: what to look for.
    private var sketch: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                bar(54)
                bar(66)
                Text(L("Хуки")).font(.caption.weight(.semibold)).padding(.horizontal, 7).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.amber.opacity(0.3)))
                bar(48)
            }
            .frame(width: 104, alignment: .leading)
            .padding(10)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "…/Cooldown/hook.sh").font(.system(size: 11, design: .monospaced))
                    bar(90)
                }
                Spacer()
                Text(L("Доверять")).font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Theme.amber.opacity(0.85))).foregroundStyle(.white)
            }
            .padding(12)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
        .accessibilityHidden(true)
    }

    private func bar(_ width: CGFloat) -> some View { Capsule().fill(Color.primary.opacity(0.14)).frame(width: width, height: 6) }
}

/// The two things only macOS can grant: where to click, and whether it is done yet.
private struct PermissionsCard: View {
    @State private var accessibility = ClaudeSender.hasPermission
    @State private var notifications: Bool?
    @State private var login = LoginItem.isEnabled
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Well {
            StepTitle(number: 4, text: L("Разрешения и запуск"))
            row(L("Открывать при входе в систему"), ok: login, button: L("Включить"),
                detail: L("Без этого после перезагрузки Mac защита VPN не поставит приложения на паузу, а карточки не придут.")) {
                try? LoginItem.set(true)
                // Turned off earlier in System Settings: only there it can be allowed again.
                if !LoginItem.isEnabled { SMAppService.openSystemSettingsLoginItems() }
                login = LoginItem.isEnabled
            }
            Footnote(text: L("Остальное может разрешить только сам человек, поэтому Cooldown откроет нужный раздел настроек."))
            row(L("Универсальный доступ"), ok: accessibility,
                detail: L("Нужен, чтобы видеть ответы Claude Desktop и продолжать чаты. В открывшемся окне включите переключатель рядом с Cooldown.")) {
                ClaudeSender.requestPermission()
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            row(L("Уведомления"), ok: notifications ?? true,
                detail: L("Нужны, чтобы сообщать о лимитах, пока вы не смотрите на экран. Найдите Cooldown в списке и разрешите уведомления.")) {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
            }
        }
        .task { await update() }
        .onReceive(timer) { _ in Task { await update() } }
    }

    private func update() async {
        accessibility = ClaudeSender.hasPermission
        login = LoginItem.isEnabled
        guard Bundle.main.bundleIdentifier != nil else { return }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        notifications = status == .authorized || status == .provisional
    }

    private func row(_ title: String, ok: Bool, button: String = L("Открыть настройки"), detail: String, open: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if !ok { Footnote(text: detail) }
            }
            Spacer()
            if ok {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.mint).accessibilityLabel(L("Готово"))
            } else {
                Button(button, action: open)
            }
        }
    }
}

/// On the limits tab, in place of an error, when an agent still needs setting up.
struct SetupPrompt: View {
    let provider: ProviderID
    @ObservedObject private var setup = AgentSetup.shared

    var body: some View {
        Well {
            Label(setup.agent(provider).stage == .missing ? L("%@ не установлен", provider.toolName) : L("Войдите в %@", provider.toolName),
                  systemImage: "wand.and.stars").font(.system(size: 14, weight: .semibold))
            Footnote(text: L("Без этого Cooldown не может показать лимиты. Настройка займёт пару минут."))
            Button(L("Настроить")) { SetupWindow.shared.show() }.buttonStyle(.glassProminent).tint(Theme.tint(for: provider))
        }
    }
}
