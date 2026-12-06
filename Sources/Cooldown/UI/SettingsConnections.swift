import AppKit
import SwiftUI

/// One line about a connection: what state it is in, in a word or two, and how worrying that is.
struct ConnectionStatus: Equatable {
    enum Tone { case ok, warning, danger, off }
    var text: String
    var tone: Tone

    @MainActor
    static func of(_ page: SettingsPane, model: AppModel) -> ConnectionStatus {
        switch page {
        case .claude, .codex: return agent(page == .claude ? .claude : .codex, model: model)
        case .antigravity:
            if AgentSetup.shared.skipped.contains(.antigravity) { return .init(text: L("Скрыт"), tone: .off) }
            if model.antigravity.snapshot != nil { return .init(text: L("Работает"), tone: .ok) }
            if AntigravityLimits.binary == nil { return .init(text: L("Не установлен"), tone: .off) }
            return .init(text: L("Нет лимитов"), tone: .warning)
        case .vpn:
            guard Settings.guardEnabled else { return .init(text: L("Выключена"), tone: .off) }
            if let until = Settings.guardPausedUntil, until > Date() { return .init(text: L("Пауза до %@", Format.clock(until)), tone: .warning) }
            let route = RouteGuard.shared
            if !route.blocked.isEmpty { return .init(text: L("VPN не работает"), tone: .danger) }
            // The country code: a pill stays short ("Работает · US").
            let country = GuardService.watched.compactMap { route.readings[$0] }.first { $0.verdict == .ok }?.exit?.country
            return .init(text: country.map { L("Работает · %@", $0) } ?? L("Проверяю…"), tone: country == nil ? .off : .ok)
        case .iphone:
            let link = PhoneLink.shared
            if link.devices.contains(where: \.online) { return .init(text: L("На связи"), tone: .ok) }
            if !link.devices.isEmpty || !(link.account?.peers.isEmpty ?? true) { return .init(text: L("Подключён"), tone: .ok) }
            return .init(text: L("Не подключён"), tone: .off)
        default: return .init(text: "", tone: .off)
        }
    }

    @MainActor
    private static func agent(_ provider: ProviderID, model: AppModel) -> ConnectionStatus {
        let setup = AgentSetup.shared
        if setup.skipped.contains(provider) { return .init(text: L("Скрыт"), tone: .off) }
        switch setup.agent(provider).stage {
        case .checking, .installing, .signingIn: return .init(text: L("Проверяю…"), tone: .off)
        case .missing: return .init(text: L("Не установлен"), tone: .off)
        case .signedOut: return .init(text: L("Нужен вход"), tone: .warning)
        case .ready: break
        }
        if provider == .codex, case .needsTrust = AgentHooks.status(.codex) { return .init(text: L("Ждёт одобрения"), tone: .warning) }
        if model.store(provider).snapshot == nil, model.store(provider).limitError != nil { return .init(text: L("Нет лимитов"), tone: .warning) }
        return .init(text: L("Работает"), tone: .ok)
    }
}

struct StatusPill: View {
    let status: ConnectionStatus

    var body: some View {
        Text(status.text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(status.tone == .off ? 0.12 : 0.16)))
            .foregroundStyle(status.tone == .off ? Color.secondary : color)
    }

    private var color: Color {
        switch status.tone {
        case .ok: return Theme.mintText
        case .warning: return Theme.amberText
        case .danger: return Theme.signal
        case .off: return .primary
        }
    }
}

/// Settings → Connections: each agent, the VPN guard and the iPhone, with how it is doing.
struct ConnectionsPane: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var setup = AgentSetup.shared
    @ObservedObject private var route = RouteGuard.shared
    @ObservedObject private var link = PhoneLink.shared

    var body: some View {
        Section {
            ForEach(SettingsPane.connectionPages) { page in
                Button { SettingsWindow.shared.navigation.pane = page } label: {
                    HStack(spacing: 12) {
                        PaneIcon(pane: page, size: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(page.title)
                            Text(page.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        StatusPill(status: ConnectionStatus.of(page, model: model))
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } footer: {
            Footnote(text: L("Нажмите на строку: там видно, что работает, и есть настройки."))
        }
        .task { await setup.refresh() }
    }
}

/// The top of an agent's page: what must be true for Cooldown to work with it, each with its fix.
struct AgentChecks: View {
    let provider: ProviderID
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var setup = AgentSetup.shared
    @State private var accessibility = ClaudeSender.hasPermission
    private let tick = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    struct Fix {
        let title: String
        let run: () -> Void
    }

    private var stage: AgentSetup.Stage { setup.agent(provider).stage }
    private var store: ProviderStore { model.store(provider) }
    private var unknownYet: Bool { [.checking, .missing, .installing].contains(stage) }

    private var installFix: Fix? {
        guard stage == .missing else { return nil }
        let setup = setup, provider = provider
        return Fix(title: L("Установить")) { setup.install(provider) }
    }

    private var signInFix: Fix? {
        guard stage == .signedOut else { return nil }
        let setup = setup, provider = provider
        return Fix(title: L("Войти")) { setup.signIn(provider) }
    }

    private var limitsFix: Fix? {
        guard stage == .ready, store.snapshot == nil else { return nil }
        let model = model
        return Fix(title: L("Обновить")) { Task { await model.refreshLimits() } }
    }

    private var accessFix: Fix? {
        guard !accessibility else { return nil }
        return Fix(title: L("Разрешить")) {
            ClaudeSender.requestPermission()
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    var body: some View {
        if !setup.skipped.contains(provider) {
            Section {
                CheckRow(title: L("Программа установлена"), ok: stage == .checking ? nil : stage != .missing && stage != .installing, fix: installFix)
                CheckRow(title: L("Вход в аккаунт"), ok: unknownYet ? nil : stage == .ready, fix: signInFix)
                CheckRow(title: L("Лимиты видны"), ok: stage == .ready ? store.snapshot != nil : nil,
                         detail: store.snapshot == nil ? store.limitError : nil, fix: limitsFix)
                if provider == .claude {
                    CheckRow(title: L("Универсальный доступ — для чатов Claude"), ok: accessibility, fix: accessFix)
                }
            } header: { Text(L("Проверка")) }
            .onReceive(tick) { _ in accessibility = ClaudeSender.hasPermission }
            .task { await setup.refresh() }
        }
    }
}

/// ✓ / ! / not yet, a title, and the button that fixes it.
struct CheckRow: View {
    let title: String
    /// nil: not known yet, or not reachable before an earlier step is done.
    let ok: Bool?
    var detail: String? = nil
    var fix: AgentChecks.Fix? = nil

    var body: some View {
        HStack(spacing: 10) {
            icon.frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Footnote(text: detail) }
            }
            Spacer()
            if let fix { Button(fix.title, action: fix.run) }
        }
    }

    @ViewBuilder private var icon: some View {
        switch ok {
        case .some(true): Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.mint)
        case .some(false): Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.amber)
        case .none: Image(systemName: "circle.dashed").foregroundStyle(.tertiary)
        }
    }
}
