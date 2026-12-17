import AppKit
import Combine
import CooldownLink
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

// MARK: The window

/// Settings in a window of their own, laid out like System Settings: categories on the left,
/// grouped options on the right. While it is open Cooldown shows in the Dock and ⌘-Tab, so the
/// window is as easy to get back to as any other.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    let navigation = SettingsNavigation()
    private var window: NSWindow?

    func show(_ pane: SettingsPane? = nil) {
        if let pane { navigation.open(pane) }
        if window == nil { window = make() }
        StatusController.shared?.close()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func setTitle(_ title: String) { window?.title = title }

    /// A window for a picture: not remembered, not shown, on the given pane, its controls drawn
    /// as in a window in front (one off screen is never the key window).
    func makeForPicture(_ pane: SettingsPane, height: CGFloat) -> NSWindow {
        navigation.open(pane)
        let window = make(picture: true)
        window.setFrameAutosaveName("")
        window.setContentSize(NSSize(width: 780, height: height))
        return window
    }

    private func make(picture: Bool = false) -> NSWindow {
        let base = SettingsRoot(navigation: navigation).environmentObject(AppModel.shared)
        let root = picture ? AnyView(base.environment(\.pictureMode, true)) : AnyView(base)
        let controller = NSHostingController(rootView: root)
        let window = picture ? PictureWindow(contentViewController: controller) : NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.title = L("Настройки Cooldown")
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.toolbar = NSToolbar(identifier: "settings")
        window.setContentSize(NSSize(width: 780, height: 580))
        window.contentMinSize = NSSize(width: 680, height: 460)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("CooldownSettings")
        if !window.setFrameUsingName("CooldownSettings") { window.center() }
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        // Back to a menu bar app: no Dock icon once the last window is gone.
        let closing = notification.object as? NSWindow
        DispatchQueue.main.async {
            AppWindows.leftClosed(closing)
            // Let the content go: a closed window's panes must not keep polling (hook files, route
            // ticks). The next show builds it again where it was (pane and frame are remembered).
            if let closing, closing === self.window, !closing.isVisible { self.window = nil }
        }
    }
}

@MainActor
final class SettingsNavigation: ObservableObject {
    /// The page on screen: a sidebar section, or one connection's own page.
    @Published var pane: SettingsPane = .general

    /// A pane merged into a bigger page opens that page.
    func open(_ target: SettingsPane) { pane = target.page }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    /// Pages in the sidebar, each one level deep, like System Settings.
    case general, menubar, notifications, claude, codex, antigravity, vpn, iphone, advanced, about
    /// Parts of a bigger page (kept for links from cards and the menu).
    case quiet, updates, data, diagnostics

    var id: String { rawValue }

    /// The sidebar in groups: a heading (or none) and its pages.
    static let sidebarGroups: [(heading: String?, panes: [SettingsPane])] = [
        (nil, [.general, .menubar, .notifications]),
        (L("Агенты"), [.claude, .codex, .antigravity]),
        (L("Защита и связь"), [.vpn, .iphone]),
        (nil, [.advanced, .about]),
    ]
    /// Pages whose header shows a status pill.
    static let statusPages: [SettingsPane] = [.claude, .codex, .antigravity, .vpn, .iphone]

    /// Where this pane lives now: merged parts open their page, connection pages stay themselves.
    var page: SettingsPane {
        switch self {
        case .quiet: return .notifications
        case .updates: return .about
        case .data, .diagnostics: return .advanced
        default: return self
        }
    }


    /// The panes shown together on this page (for search).
    var members: [SettingsPane] {
        switch self {
        case .notifications: return [.notifications, .quiet]
        case .advanced: return [.advanced, .diagnostics, .data]
        case .about: return [.about, .updates]
        default: return [self]
        }
    }

    var title: String {
        switch self {
        case .general: return L("Основные")
        case .advanced: return L("Дополнительно")
        case .menubar: return L("Строка меню")
        case .notifications: return L("Уведомления")
        case .iphone: return "iPhone"
        case .quiet: return L("Тишина")
        case .vpn: return L("Защита VPN")
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .antigravity: return "Antigravity"
        case .updates: return L("Обновления")
        case .data: return L("Статистика")
        case .diagnostics: return L("Диагностика")
        case .about: return L("О Cooldown")
        }
    }

    var subtitle: String {
        switch self {
        case .general: return L("Готовность, запуск и время")
        case .advanced: return L("Диагностика, данные и отчёт")
        case .menubar: return L("Как выглядит значок и что он показывает")
        case .notifications: return L("Карточки, звуки и тишина")
        case .iphone: return L("Пульт Cooldown в кармане")
        case .quiet: return L("Фокусировка и тихие часы")
        case .vpn: return L("Агенты не выходят в сеть мимо VPN")
        case .codex: return L("Автопродолжение и связь с Codex")
        case .claude: return L("Лимиты, чаты и связь с Claude")
        case .antigravity: return L("Лимиты и защита VPN")
        case .updates: return L("Новые версии с GitHub")
        case .data: return L("История, таблица и демо")
        case .diagnostics: return L("Проверить, что всё работает")
        case .about: return L("Версия, обновления и помощь")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .advanced: return "slider.horizontal.3"
        case .menubar: return "menubar.rectangle"
        case .notifications: return "bell.badge.fill"
        case .iphone: return "iphone"
        case .quiet: return "moon.fill"
        case .vpn: return "checkmark.shield.fill"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .claude: return "sparkle"
        case .antigravity: return "arrow.up.circle.fill"
        case .updates: return "arrow.down.circle.fill"
        case .data: return "chart.bar.fill"
        case .diagnostics: return "stethoscope"
        case .about: return "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: return Color(white: 0.55)
        case .advanced: return Color(white: 0.4)
        case .menubar: return Color(red: 0.22, green: 0.5, blue: 0.98)
        case .notifications: return Color(red: 0.98, green: 0.27, blue: 0.3)
        case .iphone: return Color(red: 0.15, green: 0.15, blue: 0.17)
        case .quiet: return Color(red: 0.36, green: 0.33, blue: 0.9)
        case .vpn: return Color(red: 0.12, green: 0.62, blue: 0.42)
        case .codex: return Color(red: 0.25, green: 0.36, blue: 0.92)
        case .claude: return Color(red: 0.86, green: 0.47, blue: 0.32)
        case .antigravity: return Color(red: 0.47, green: 0.32, blue: 0.86)
        case .updates: return Color(red: 0.2, green: 0.72, blue: 0.4)
        case .data: return Color(red: 0.62, green: 0.36, blue: 0.9)
        case .diagnostics: return Color(red: 0.1, green: 0.66, blue: 0.7)
        case .about: return Color(white: 0.45)
        }
    }

    /// Words to find this pane by in the sidebar's search.
    var keywords: String {
        switch self {
        case .general: return L("готовность разрешения автозапуск вход частота проверка лимитов часовой пояс время")
        case .advanced: return L("дополнительно экспорт данные")
        case .menubar: return L("значок проценты линии свечение активность")
        case .notifications: return L("карточки баннеры звуки лимит сброс задачи запросы разрешения итоги проекты")
        case .iphone: return L("телефон пульт qr код подключить live activity уведомления кнопки")
        case .quiet: return L("фокус не беспокоить сон ночь тихие часы")
        case .vpn: return L("vpn маршрут страна бан блокировка защита заморозка адрес сервер роутер")
        case .codex: return L("codex путь хуки сигналы автопродолжение перезапуск")
        case .claude: return L("claude code desktop usage аккаунт строка статуса хуки сигналы окно кэш продлить")
        case .antigravity: return L("antigravity agy google gemini лимиты путь хук")
        case .updates: return L("версия github обновить скачивать")
        case .data: return L("csv таблица экспорт пересобрать демо")
        case .diagnostics: return L("проверка отчёт ошибки не работает тест")
        case .about: return L("лицензия mit благодарности выйти помощь мастер рассказ горячая клавиша меню")
        }
    }
}

// MARK: Layout

private struct SettingsRoot: View {
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject private var updater = GitHubUpdater.shared
    @State private var search = ""

    /// A new version waits: a dot on About, where it is installed.
    private var update: Bool { updater.available != nil || updater.readyVersion != nil }

    /// The sidebar's groups, narrowed by the search (a group with nothing left goes away).
    private var groups: [(heading: String?, panes: [SettingsPane])] {
        let term = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !term.isEmpty else { return SettingsPane.sidebarGroups }
        return SettingsPane.sidebarGroups.map { group in
            (group.heading, group.panes.filter { page in
                page.members.contains { "\($0.title) \($0.subtitle) \($0.keywords)".lowercased().contains(term) }
            })
        }.filter { !$0.panes.isEmpty }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { navigation.pane.page }, set: { if let pane = $0, pane != navigation.pane.page { navigation.pane = pane } })) {
                ForEach(groups.indices, id: \.self) { index in
                    let group = groups[index]
                    Section {
                        ForEach(group.panes) { pane in
                            Label {
                                HStack {
                                    Text(pane.title)
                                    if pane == .about && update {
                                        Spacer()
                                        UpdateDot().help(L("Есть новая версия"))
                                    }
                                }
                            } icon: {
                                PaneIcon(pane: pane, size: 22)
                            }
                            .tag(pane)
                        }
                    } header: {
                        if let heading = group.heading { Text(heading) }
                    }
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: L("Поиск"))
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            PaneView(pane: navigation.pane)
                .id(navigation.pane)
        }
        .frame(minWidth: 680, minHeight: 460)
        // Like System Settings: the window is named after the open category.
        .onChange(of: navigation.pane, initial: true) { _, pane in SettingsWindow.shared.setTitle(pane.title) }
    }
}

struct PaneIcon: View {
    let pane: SettingsPane
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(pane.color.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: pane.symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .shadow(color: pane.color.opacity(0.25), radius: size * 0.1, y: size * 0.04)
    }
}

private struct PaneView: View {
    let pane: SettingsPane
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Form {
            if SettingsPane.statusPages.contains(pane) {
                Section { header(status: ConnectionStatus.of(pane, model: model)) }
            } else if pane != .about {
                Section { header(status: nil) }
            }
            switch pane.page {
            case .general: GeneralPane()
            case .menubar: MenuBarPane()
            case .notifications: NotificationsPane(); QuietPane()
            case .advanced: DiagnosticsPane(); DataPane()
            case .about: AboutPane(); UpdatesPane(); HelpSection(); QuitSection()
            case .iphone: PhonePane()
            case .vpn: GuardPane()
            case .codex: HiddenRow(provider: .codex); AgentChecks(provider: .codex); CodexPane()
            case .claude: HiddenRow(provider: .claude); AgentChecks(provider: .claude); ClaudePane()
            case .antigravity: HiddenRow(provider: .antigravity); AntigravityPane()
            default: EmptyView()
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // A little more air per row than the default: easier to read and to hit.
        .environment(\.defaultMinListRowHeight, 34)
    }

    private func header(status: ConnectionStatus?) -> some View {
        HStack(spacing: 14) {
            PaneIcon(pane: pane, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(pane.title).font(.system(size: 20, weight: .bold))
                Text(pane.subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let status { StatusPill(status: status) }
        }
        .padding(.vertical, 4)
    }
}

/// A switch with a line of explanation under its title, the way System Settings writes them.
struct OptionToggle: View {
    let title: String
    var detail: String? = nil
    /// A small leading symbol, for lists people scan (kinds of notifications).
    var symbol: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        // The explanation waits behind ⓘ (and the tooltip): a row is its name and its switch.
        Toggle(isOn: $isOn) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 20).padding(.trailing, 4)
                }
                Text(title)
                if let detail { InfoButton(text: detail) }
            }
        }
        .settingsSwitch()
        .help(detail ?? "")
    }
}

/// ⓘ: the longer explanation of a setting, in a popover.
struct InfoButton: View {
    let text: String
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(text)
        .accessibilityLabel(L("Подробнее"))
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                .frame(width: 300, alignment: .leading).padding(14)
        }
    }
}

/// A row with a button on the right, centred against a two-line label (LabeledContent pins the
/// button to the first line, which looks lopsided).
struct ActionRow<Action: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Footnote(text: detail)
            }
            Spacer(minLength: 0)
            action
        }
    }
}

struct Footnote: View {
    let text: String
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: Основные

private struct GeneralPane: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(SettingsKey.refreshInterval) private var refreshInterval: Double = 60
    @AppStorage(SettingsKey.displayTimeZone) private var displayZone = ""
    @State private var launchAtLogin = LoginItem.isEnabled
    /// The switch is being set to what macOS reports: not a change by the person.
    @State private var syncingLogin = false
    @State private var loginNeedsApproval = false
    @State private var problem: String?

    var body: some View {
        Section(L("Готовность")) {
            ReadinessRows()
        }
        Section {
            OptionToggle(title: L("Открывать при входе в систему"), detail: L("Cooldown запустится сам после перезагрузки Mac."), isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, enabled in
                    guard !syncingLogin else { syncingLogin = false; return }
                    problem = nil
                    do { try LoginItem.set(enabled) } catch {
                        problem = L("Автозапуск: %@", "\(error.localizedDescription)")
                    }
                    syncLoginItem()
                }
                .onAppear(perform: syncLoginItem)
            if loginNeedsApproval {
                HStack {
                    Footnote(text: L("Автозапуск ждёт разрешения: Системные настройки → Основные → Объекты входа."))
                    Spacer()
                    Button(L("Открыть Системные настройки")) { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            Picker(selection: $refreshInterval) {
                Text(L("Каждые 30 секунд")).tag(30.0)
                Text(L("Каждую минуту")).tag(60.0)
                Text(L("Каждые 2 минуты")).tag(120.0)
                Text(L("Каждые 5 минут")).tag(300.0)
            } label: {
                HStack(spacing: 5) {
                    Text(L("Проверять лимиты, пока окно открыто"))
                    InfoButton(text: L("В остальное время Cooldown узнаёт о работе агентов по событиям и не тратит ресурсы."))
                }
            }
            .onChange(of: refreshInterval) { _, _ in model.schedule() }
            if let problem { Footnote(text: problem) }
        } header: { Text(L("Запуск")) }
        Section {
            Picker(selection: $displayZone) {
                Text(L("Как в системе — %@", Self.zoneName(NSTimeZone.system))).tag("")
                Divider()
                ForEach(Self.zones(including: displayZone), id: \.identifier) { zone in
                    Text(Self.zoneName(zone)).tag(zone.identifier)
                }
            } label: {
                HStack(spacing: 5) {
                    Text(L("Часовой пояс Cooldown"))
                    InfoButton(text: L("В этом поясе Cooldown показывает время сброса лимитов, карточки, «сегодня» и тихие часы. Пояс Mac, который видят программы и сайты, не меняется."))
                }
            }
            .onChange(of: displayZone) { _, _ in
                Settings.applyTimeZone()
                model.updateMenuImage(animated: false)
                model.updateMenuTooltip()
            }
        } header: { Text(L("Время")) }
    }

    /// Zones people pick most (around the services' unsupported countries and where VPNs go out),
    /// plus the chosen one if it is elsewhere; east to west by offset.
    private static let common = ["Europe/Kaliningrad", "Europe/Moscow", "Europe/Samara", "Asia/Yekaterinburg", "Asia/Omsk",
                                 "Asia/Novosibirsk", "Asia/Krasnoyarsk", "Asia/Irkutsk", "Asia/Yakutsk", "Asia/Vladivostok",
                                 "Europe/Minsk", "Europe/Kyiv", "Asia/Almaty", "Asia/Tashkent", "Asia/Bishkek", "Asia/Tbilisi",
                                 "Asia/Yerevan", "Asia/Baku", "Europe/Istanbul", "Asia/Dubai", "Europe/Berlin", "Europe/London",
                                 "America/New_York", "America/Chicago", "America/Los_Angeles", "Asia/Shanghai", "Asia/Tokyo"]

    static func zones(including chosen: String) -> [TimeZone] {
        let ids = common + (chosen.isEmpty || common.contains(chosen) ? [] : [chosen])
        let now = Date()
        return ids.compactMap(TimeZone.init(identifier:))
            .sorted { $0.secondsFromGMT(for: now) == $1.secondsFromGMT(for: now) ? zoneName($0) < zoneName($1)
                                                                                 : $0.secondsFromGMT(for: now) < $1.secondsFromGMT(for: now) }
    }

    /// "Moscow (GMT+3)" in the person's language. A city, not the zone's name:
    /// Moscow and Minsk, or Krasnoyarsk and Novosibirsk, share one.
    static func zoneName(_ zone: TimeZone) -> String {
        let city = DateFormatter()
        city.locale = AppLanguage.locale
        city.timeZone = zone
        city.dateFormat = "VVV"
        let name = city.string(from: Date())
        let seconds = zone.secondsFromGMT(for: Date())
        let hours = seconds / 3600, minutes = abs(seconds % 3600) / 60
        let offset = "GMT" + (hours >= 0 ? "+" : "−") + "\(abs(hours))" + (minutes > 0 ? String(format: ":%02d", minutes) : "")
        return "\(name) (\(offset))"
    }

    /// The switch shows what macOS says, not what was asked: a failed change or one still
    /// waiting for approval in System Settings shows as off.
    private func syncLoginItem() {
        let status = SMAppService.mainApp.status
        loginNeedsApproval = status == .requiresApproval
        let actual = status == .enabled
        if actual != launchAtLogin {
            syncingLogin = true
            launchAtLogin = actual
        }
    }
}

/// What works and what still needs a click, one row each, with the fix right there.
private struct ReadinessRows: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var usage = ClaudeUsageStatus.shared
    @StateObject private var state = ReadinessState()

    var body: some View {
        Group {
            // Agents, the VPN guard and the iPhone: each has its own page with its checks.
            let worried = SettingsPane.statusPages.filter { [.warning, .danger].contains(ConnectionStatus.of($0, model: model).tone) }
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted").frame(width: 20).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Агенты, защита VPN и iPhone"))
                    if !worried.isEmpty { Footnote(text: L("Нужно внимание: %@", worried.map(\.title).joined(separator: ", "))) }
                }
                Spacer()
                if let first = worried.first {
                    Button(L("Открыть")) { SettingsWindow.shared.navigation.pane = first }
                } else {
                    Label(L("Работает"), systemImage: "checkmark.circle.fill").labelStyle(.iconOnly).foregroundStyle(Theme.mint)
                        .help(L("Работает"))
                }
            }
            row(L("Уведомления"), symbol: "bell", ok: state.notifications ?? true,
                detail: state.notifications == false ? L("Выключены в Системных настройках.") : nil) {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
            }
            row(L("Универсальный доступ"), symbol: "accessibility", ok: state.accessibility,
                detail: state.accessibility ? nil : L("Нужен, чтобы видеть ответы Claude Desktop, продолжать чаты и отвечать на запросы. Если Cooldown там уже включён, удалите запись кнопкой «−» и нажмите «Исправить» снова.")) {
                ClaudeSender.requestPermission()
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
        }
        .onAppear { state.start() }
        .onDisappear { state.stop() }
    }

    private func row(_ title: String, symbol: String, ok: Bool, detail: String?, fix: (() -> Void)? = nil) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if !ok, let detail { Footnote(text: detail) }
            }
            Spacer()
            if ok {
                Label(L("Работает"), systemImage: "checkmark.circle.fill").labelStyle(.iconOnly).foregroundStyle(Theme.mint)
                    .help(L("Работает"))
            } else if let fix {
                Button(L("Исправить"), action: fix)
            } else {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.amber)
            }
        }
    }
}

/// Permissions get granted in System Settings while this pane is open: keep looking.
@MainActor
private final class ReadinessState: ObservableObject {
    @Published var notifications: Bool?
    @Published var accessibility = ClaudeSender.hasPermission
    private var task: Task<Void, Never>?

    func start() {
        task?.cancel()
        task = Task { [weak self] in
            // Notification settings exist only for an app bundle (a bare build for pictures has none).
            let bundled = Bundle.main.bundleURL.pathExtension == "app"
            while !Task.isCancelled {
                let settings = bundled ? await UNUserNotificationCenter.current().notificationSettings() : nil
                // The pane went away without onDisappear (its window was released): stop looking.
                guard let self else { return }
                if let settings { self.notifications = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional }
                self.accessibility = ClaudeSender.hasPermission
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stop() { task?.cancel() }
    deinit { task?.cancel() }
}

// MARK: Строка меню

private struct MenuBarPane: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(SettingsKey.showPercent) private var showPercent = true
    @AppStorage(SettingsKey.menuSource) private var menuSource = "lowest"
    @AppStorage(SettingsKey.menuWindow) private var menuWindow = "session"
    @AppStorage(SettingsKey.limitsShowUsed) private var limitsShowUsed = false
    @AppStorage(SettingsKey.showActivity) private var showActivity = true
    @ObservedObject private var setup = AgentSetup.shared
    @State private var image: NSImage?

    /// Where an agent shows: a line on the icon (and its tab), its tab only, or nowhere.
    private enum Place: Hashable { case line, tab, hidden }

    /// The agents with a line now, as the menu bar draws them (hidden or missing ones left out).
    private var chosen: [ProviderID] {
        let picked = Settings.menuProviders(menuSource).filter(ProviderID.shown.contains)
        return picked.isEmpty ? Array(ProviderID.shown.prefix(2)) : picked
    }

    /// The agents listed here: Codex and Claude always (a hidden one can be brought back), Antigravity
    /// once it is installed.
    private var listed: [ProviderID] { ProviderID.agents + (AntigravityLimits.installed ? [.antigravity] : []) }

    /// Hiding is for Codex and Claude (Antigravity's limits are read whenever it is installed), and
    /// never the last agent left: with nothing shown, nothing would be refreshed.
    private func canHide(_ provider: ProviderID) -> Bool {
        guard ProviderID.agents.contains(provider) else { return false }
        let others = listed.filter { $0 != provider && !setup.skipped.contains($0) }
        return !others.isEmpty
    }

    /// One choice per agent. A line is added up to two and the last one stays; hiding an agent
    /// takes away its tab and line and stops asking for its limits.
    private func placeBinding(_ provider: ProviderID) -> Binding<Place> {
        Binding(get: {
            setup.skipped.contains(provider) ? .hidden : chosen.contains(provider) ? .line : .tab
        }, set: { place in
            if place == .hidden {
                guard canHide(provider) else { return }
                setup.setSkipped(provider, true)
                return
            }
            let lines = chosen.filter { $0 != provider }
            setup.setSkipped(provider, false)
            let next = place == .line ? lines + [provider] : lines
            guard !next.isEmpty else { return }
            menuSource = ProviderID.allCases.filter(next.contains).map(\.rawValue).joined(separator: ",")
        })
    }

    var body: some View {
        Section {
            HStack {
                Spacer()
                // The icon as it is in the menu bar right now.
                HStack(spacing: 14) {
                    Image(systemName: "wifi").foregroundStyle(.white.opacity(0.85))
                    if let image { Image(nsImage: image) }
                    Text(Date(), format: .dateTime.hour().minute()).foregroundStyle(.white.opacity(0.9))
                }
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(Capsule().fill(LinearGradient(colors: [Color(white: 0.16), Color(white: 0.1)], startPoint: .top, endPoint: .bottom)))
                .environment(\.colorScheme, .dark)
                Spacer()
            }
            .padding(.vertical, 10)
        } footer: {
            Footnote(text: limitsShowUsed ? L("Так значок выглядит сейчас. Длина линии — сколько использовано в выбранном окне.")
                                          : L("Так значок выглядит сейчас. Длина линии — сколько осталось в выбранном окне."))
        }
        Section {
            ForEach(listed) { provider in
                Picker(provider.displayName, selection: placeBinding(provider)) {
                    Text(L("На значке и в окне")).tag(Place.line)
                        .selectionDisabled(chosen.count >= 2 && !chosen.contains(provider))
                    Text(L("Только в окне")).tag(Place.tab)
                        .selectionDisabled(chosen == [provider])
                    if ProviderID.agents.contains(provider) {
                        Divider()
                        Text(L("Скрыть совсем")).tag(Place.hidden)
                            .selectionDisabled(!setup.skipped.contains(provider) && !canHide(provider))
                    }
                }
            }
        } header: { Text(L("Агенты")) } footer: {
            Footnote(text: L("«Только в окне»: вкладка в окне Cooldown есть, линии на значке нет. «Скрыть совсем»: ни вкладки, ни линии, лимиты не запрашиваются; если агент снова заработает, Cooldown вернёт его сам. Линий на значке — одна или две, в порядке Codex, Claude, Antigravity."))
        }
        Section {
            OptionToggle(title: L("Проценты рядом с линиями"), isOn: $showPercent)
            Picker(L("Окно в строке меню"), selection: $menuWindow) {
                Text(L("5 часов")).tag("session")
                Text(L("Неделя")).tag("weekly")
            }
            Picker(L("Проценты"), selection: $limitsShowUsed) {
                Text(L("Сколько осталось")).tag(false)
                Text(L("Сколько использовано")).tag(true)
            }
            OptionToggle(title: L("Показывать, когда агент работает"),
                         detail: L("По линии работающего агента пробегает мягкий свет; оранжевая точка — агент ждёт вашего решения."),
                         isOn: $showActivity)
        }
        .onChange(of: showPercent) { _, _ in model.updateMenuImage(animated: false) }
        .onChange(of: menuSource) { _, _ in model.updateMenuImage(animated: true) }
        .onChange(of: menuWindow) { _, _ in model.updateMenuImage(animated: true) }
        .onChange(of: limitsShowUsed) { _, _ in
            // The panel follows by itself (its views read the same key); the menu bar, its
            // tooltip and the phone are told.
            model.updateMenuImage(animated: true)
            model.updateMenuTooltip()
            PhoneLink.shared.scheduleState()
        }
        .onChange(of: showActivity) { _, _ in model.activityChanged() }
        .onAppear { image = model.menuImage }
        .onReceive(model.menuImageChanges.throttle(for: .milliseconds(200), scheduler: RunLoop.main, latest: true)) { image = $0 }
    }
}

// MARK: Уведомления

private struct NotificationsPane: View {
    @AppStorage(SettingsKey.toasts) private var toasts = true
    @AppStorage(SettingsKey.cardsWhenFront) private var cardsWhenFront = false
    @AppStorage(SettingsKey.cardsInCapture) private var cardsInCapture = false
    @AppStorage(SettingsKey.notifyThresholds) private var notifyThresholds = true
    @AppStorage(SettingsKey.notifyReset) private var notifyReset = true
    @AppStorage(SettingsKey.notifyPace) private var notifyPace = true
    @AppStorage(SettingsKey.notifyFinished) private var notifyFinished = true
    @AppStorage(SettingsKey.notifyAttention) private var notifyAttention = true
    @AppStorage(SettingsKey.notifyTasks) private var notifyTasks = true
    @AppStorage(SettingsKey.weeklySummary) private var weeklySummary = true
    @AppStorage(SettingsKey.notifyProjects) private var notifyProjects = true
    @AppStorage(SettingsKey.soundFinished) private var soundFinished = false
    @AppStorage(SettingsKey.soundAttention) private var soundAttention = false
    @AppStorage(SettingsKey.soundReset) private var soundReset = false

    /// 0 none, 1 attention, 2 attention + reset, 3 all; -1 another mix.
    private var sound: Int {
        switch (soundFinished, soundAttention, soundReset) {
        case (false, false, false): return 0
        case (false, true, false): return 1
        case (false, true, true): return 2
        case (true, true, true): return 3
        default: return -1
        }
    }

    private func setSound(_ choice: Int) {
        guard choice >= 0 else { return }
        soundAttention = choice >= 1
        soundReset = choice >= 2
        soundFinished = choice >= 3
        if choice > 0 { CardSound.play(for: .attention) }
    }

    var body: some View {
        Section {
            OptionToggle(title: L("Карточки под значком"), detail: L("Стеклянные карточки с кнопками. Выключено — обычные баннеры macOS."), isOn: $toasts)
            OptionToggle(title: L("Даже если агент на экране"),
                         detail: L("Выключено: пока вы в Codex или Claude, Cooldown считает, что вы видите всё сами. Событие всё равно попадёт в ленту."),
                         isOn: $cardsWhenFront)
            OptionToggle(title: L("Показывать карточки на снимках экрана"),
                         detail: L("Для скриншотов и записи экрана. Выключено: карточек не видно на снимках, в записи и при показе экрана — в них бывают промпты и ответы агентов."),
                         isOn: $cardsInCapture)
                .onChange(of: cardsInCapture) { ToastController.shared.applySharing() }
            Picker(selection: Binding(get: { sound }, set: { setSound($0) })) {
                Text(L("Без звука")).tag(0)
                Text(L("Когда агент ждёт вас")).tag(1)
                Text(L("Ждёт вас и лимит восстановился")).tag(2)
                Text(L("Все карточки")).tag(3)
                if sound == -1 { Text(L("Свой набор")).tag(-1) }
            } label: {
                HStack(spacing: 5) { Text(L("Звук карточек")); InfoButton(text: L("Выбранный звук сразу проигрывается, чтобы его можно было услышать.")) }
            }
            LabeledContent(L("Примеры карточек")) { SamplesButton() }
        } header: { Text(L("Как показывать")) }
        Section(L("Лимиты")) {
            OptionToggle(title: L("Осталось 20% и 5%"), detail: L("Приходит, если вас нет за Mac или если карточка предложит, что сделать."), symbol: "gauge.with.dots.needle.33percent", isOn: $notifyThresholds)
            OptionToggle(title: L("Лимит восстановился"), symbol: "arrow.clockwise.circle", isOn: $notifyReset)
            OptionToggle(title: L("Лимит кончится раньше сброса"), detail: L("Если в вашем темпе окно закончится до времени сброса."), symbol: "hourglass", isOn: $notifyPace)
        }
        Section(L("Агенты")) {
            OptionToggle(title: L("Агент закончил задачу"), detail: L("Для задач дольше минуты, с последними словами агента."), symbol: "checkmark.circle", isOn: $notifyFinished)
            OptionToggle(title: L("Агент ждёт вашего решения"),
                         detail: L("Разрешения и вопросы Codex, Claude Code и чатов Claude — с кнопками ответа прямо на карточке."),
                         symbol: "hand.raised", isOn: $notifyAttention)
            OptionToggle(title: L("Автопродолжение"), detail: L("Задача ждёт сброса, продолжена или требует проверки."), symbol: "play.circle", isOn: $notifyTasks)
        }
        Section(L("Сводки")) {
            OptionToggle(title: L("Итоги недели"), detail: L("В воскресенье вечером."), symbol: "calendar", isOn: $weeklySummary)
            OptionToggle(title: L("Один проект тратит много недельного лимита"), detail: L("Только для Codex."), symbol: "folder", isOn: $notifyProjects)
        }

    }
}

// MARK: Тишина

private struct QuietPane: View {
    @AppStorage(SettingsKey.quietWithFocus) private var quietWithFocus = true
    @AppStorage(SettingsKey.quietHours) private var quietHours = false
    @AppStorage(SettingsKey.quietFrom) private var quietFrom = 23 * 60
    @AppStorage(SettingsKey.quietTo) private var quietTo = 8 * 60
    private let hours = Array(stride(from: 0, to: 24 * 60, by: 60))

    var body: some View {
        Section {
            OptionToggle(title: L("Молчать при фокусировке"),
                         detail: L("Пока включён «Не беспокоить», «Сон» или другой режим, всё копится в ленте, а потом приходит короткая сводка."),
                         isOn: $quietWithFocus)
            OptionToggle(title: L("Тихие часы"), detail: L("Ночью без карточек и баннеров; утром — сводка."), isOn: $quietHours)
            if quietHours {
                // Both ends on one row: "с 23:00 до 08:00".
                LabeledContent(L("Когда")) {
                    HStack(spacing: 6) {
                        Text(L("С")).foregroundStyle(.secondary)
                        hourPicker($quietFrom)
                        Text(L("до")).foregroundStyle(.secondary)
                        hourPicker($quietTo)
                    }
                }
            }
        } header: { Text(L("Тишина")) } footer: {
            Footnote(text: L("Карточки с запросами агентов в тишину тоже не показываются: запрос подождёт и будет в ленте."))
        }
    }

    private func hourPicker(_ selection: Binding<Int>) -> some View {
        Picker("", selection: selection) { ForEach(hours, id: \.self) { Text(Self.text($0)).tag($0) } }
            .labelsHidden()
            .fixedSize()
    }

    static func text(_ minutes: Int) -> String { String(format: "%02d:00", minutes / 60) }
}

// MARK: Codex

/// A hidden agent's page says so first, with the way back (hiding is chosen in Menu bar).
private struct HiddenRow: View {
    let provider: ProviderID
    @ObservedObject private var setup = AgentSetup.shared

    var body: some View {
        if setup.skipped.contains(provider) {
            Section {
                ActionRow(title: L("%@ скрыт в Cooldown", provider.toolName),
                          detail: L("Ни вкладки, ни линии в строке меню, лимиты не запрашиваются.")) {
                    Button(L("Показать")) { setup.setSkipped(provider, false) }
                }
            }
        }
    }
}

private struct CodexPane: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(SettingsKey.codexPath) private var codexPath = ""
    @AppStorage(SettingsKey.autoRestartAgents) private var autoRestart = true
    @AppStorage(SettingsKey.watchChatGPTWindow) private var watchWindow = true

    var body: some View {
        Section {
            ActionRow(title: L("Под наблюдением"),
                      detail: L("%@ из %@", "\(model.watches.filter(\.enabled).count)", "\(model.watches.count)")) {
                Button(L("Открыть задачи")) { StatusController.shared?.open(.tasks, for: .codex) }
            }
            if let error = model.relayError { Footnote(text: error) }
        } header: { Text(L("Автопродолжение")) } footer: {
            Footnote(text: L("Задача, упёршаяся в лимит, продолжается сама сразу после сброса — одно сообщение на раунд, без одобрений за вас. Включается для каждой задачи на вкладке «Задачи»."))
        }
        Section {
            HookRow(agent: .codex)
            OptionToggle(title: L("Перезапускать Codex, если он перестал отвечать"),
                         detail: L("Иногда Codex теряет связь с Cooldown: вопросы и автопродолжение перестают работать. Cooldown перезапустит его сам — только когда в нём ничего не идёт, как ⌘Q, — и скажет об этом. С iPhone перезапуск можно запустить кнопкой на карточке (с Face ID)."),
                         isOn: $autoRestart)
            OptionToggle(title: L("Следить за чатами Work в ChatGPT"),
                         detail: L("Такие чаты работают на серверах OpenAI и не оставляют следов на Mac. Через «Универсальный доступ» Cooldown видит в окне ChatGPT, какой чат сейчас работает. Ничего не уходит в сеть."),
                         isOn: $watchWindow)
        } header: { Text(L("Связь с Codex")) }
        Section {
            PathRow(label: L("Программа codex"), path: CodexPaths.binary(override: codexPath)?.path, choose: {
                if let path = chooseFile() {
                    codexPath = path
                    Task { await model.refreshLimits() }
                }
            })
            LabeledContent(L("Приложение Codex")) {
                Text(CodexApp.url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? L("не найдено"))
                    .foregroundStyle(CodexApp.url == nil ? Theme.amberText : .secondary)
            }
        } header: { Text(L("Где установлено")) } footer: {
            Footnote(text: L("Лимиты Cooldown берёт у самого Codex, даже когда тот закрыт. Это бесплатно и не тратит лимит."))
        }
    }
}

// MARK: Antigravity

private struct AntigravityPane: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(SettingsKey.antigravityPath) private var antigravityPath = ""
    @AppStorage(SettingsKey.guardEnabled) private var guardEnabled = false

    private var app: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity")
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity-ide")
    }

    var body: some View {
        Section {
            ActionRow(title: L("Защита VPN"),
                      detail: AntigravityGuard.status == .on ? L("включена") : guardEnabled ? L("не подключена") : L("защита выключена")) {
                Button(L("Открыть")) { SettingsWindow.shared.show(.vpn) }
            }
        }
        Section {
            PathRow(label: L("Помощник Antigravity для Терминала"), path: AntigravityLimits.binary?.path, choose: {
                if let path = chooseFile() {
                    antigravityPath = path
                    model.forceNext = true
                    Task { await model.refreshLimits() }
                }
            })
            LabeledContent(L("Приложение Antigravity")) {
                Text(app.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? L("не найдено"))
                    .foregroundStyle(app == nil ? Theme.amberText : .secondary)
            }
        } header: { Text(L("Где установлено")) } footer: {
            Footnote(text: L("Лимиты Cooldown узнаёт у этого помощника прямо на Mac — бесплатно, лимит не тратится. Помощник (команда agy) ставится вместе с приложением Antigravity при первом запуске."))
        }
    }
}

// MARK: Claude

private struct ClaudePane: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(SettingsKey.claudeUsageCLI) private var claudeUsageCLI = true
    @AppStorage(SettingsKey.watchClaudeWindow) private var watchClaudeWindow = true
    @AppStorage(SettingsKey.cacheWarn) private var cacheWarn = true
    @AppStorage(SettingsKey.claudePath) private var claudePath = ""
    @State private var statusLine = ClaudeStatusLine.isInstalled
    @State private var mcp = CooldownMCP.isInstalled
    @State private var message: String?

    var body: some View {
        Section {
            OptionToggle(title: L("Узнавать лимиты через Claude Code"),
                         detail: L("Cooldown заглядывает в Claude Code, чтобы узнать лимиты. Это бесплатно и не тратит лимит. Лимиты общие для всей подписки, поэтому учитывается и расход в Claude Desktop."),
                         isOn: $claudeUsageCLI)
                .onChange(of: claudeUsageCLI) { _, _ in Task { await model.refreshLimits() } }
            OptionToggle(title: L("Следить за ответами в чатах Claude"),
                         detail: L("Через «Универсальный доступ» Cooldown видит, что Claude пишет ответ или просит разрешение. Ничего не уходит в сеть."),
                         isOn: $watchClaudeWindow)
            OptionToggle(title: L("Предупреждать, что вернуться к длинному разговору станет дороже"),
                         detail: L("Claude Code держит длинный разговор наготове около часа. Потом он перечитывает его целиком, а это тратит намного больше лимита. За 15 минут до этого карточка предложит «Продлить на час». Работает, когда подключены сигналы от Claude Code."),
                         isOn: $cacheWarn)
                .onChange(of: cacheWarn) { _, _ in Task { await ClaudeCacheWatch.syncHook() } }
        } header: { Text(L("Что делает Cooldown")) }
        Section {
            HookRow(agent: .claude)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(L("Свежие лимиты во время работы Claude Code"))
                        InfoButton(text: L("После каждого ответа Claude Code сам передаст Cooldown остаток лимита. Внизу Claude Code появится строка с ним; если там уже была своя строка, она останется."))
                    }
                    Footnote(text: statusLine ? L("Подключено") : L("Не подключено"))
                }
                Spacer()
                Button(statusLine ? L("Отключить") : L("Подключить")) { toggleStatusLine() }
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(L("Прямая связь с приложением Claude"))
                        InfoButton(text: L("Claude сам сообщает Cooldown, что ответ готов, и может узнать ваши лимиты. После подключения перезапустите Claude."))
                    }
                    Footnote(text: mcp ? L("Подключено") : L("Не подключено"))
                }
                Spacer()
                Button(mcp ? L("Отключить") : L("Подключить")) { toggleMCP() }
            }
            if let message { Footnote(text: message) }
        } header: { Text(L("Связь с Claude")) }
        Section {
            PathRow(label: L("Программа claude"), path: ClaudePaths.binary(override: claudePath)?.path, choose: {
                if let path = chooseFile() { claudePath = path }
            })
        } header: { Text(L("Где установлено")) }
    }

    private func toggleStatusLine() {
        do {
            if statusLine { try ClaudeStatusLine.uninstall() } else { try ClaudeStatusLine.install() }
            statusLine = ClaudeStatusLine.isInstalled
            message = statusLine ? L("Подключено. Ваши настройки Claude Code сохранены копией.") : L("Отключено. Внизу Claude Code всё как было.")
        } catch {
            message = L("Не получилось: %@", "\(error.localizedDescription)")
        }
    }

    private func toggleMCP() {
        do {
            if mcp { try CooldownMCP.uninstall() } else { try CooldownMCP.install() }
            mcp = CooldownMCP.isInstalled
            message = mcp ? L("Подключено. Перезапустите Claude, чтобы связь заработала.")
                          : L("Отключено. Остальные настройки Claude не изменились.")
        } catch {
            message = L("Не получилось: %@", "\(error.localizedDescription)")
        }
    }
}

// MARK: Диагностика

private struct DiagnosticsPane: View {
    @ObservedObject private var diagnostics = Diagnostics.shared
    @State private var copied = false
    @State private var saving = false

    var body: some View {
        Section {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(headline).font(.headline)
                        InfoButton(text: L("Cooldown по очереди пробует каждое звено: приложения, лимиты, сигналы агентов, окно Claude, уведомления, обновления и свои правила безопасности. Ничего не отправляет и не меняет."))
                    }
                    Footnote(text: L("Ничего не отправляет и не меняет."))
                }
                Spacer()
                Button {
                    diagnostics.run()
                } label: {
                    if diagnostics.running { ProgressView().controlSize(.small) } else { Text(diagnostics.checks.isEmpty ? L("Проверить всё") : L("Проверить снова")) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(diagnostics.running)
            }
            .padding(.vertical, 2)
        }
        Section {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(L("Отчёт для разработчика")).font(.headline)
                        InfoButton(text: L("Один текстовый файл: результаты проверки, версии программ, настройки, лимиты и последние записи журнала. Названия чатов, IP-адреса, почта и имя пользователя из него убраны. Никуда не отправляется: прочитайте его и пришлите разработчику сами."))
                    }
                    Footnote(text: L("Без названий чатов и личных данных; никуда не отправляется."))
                }
                Spacer()
                Button {
                    saving = true
                    Task {
                        await DebugReport.save()
                        saving = false
                    }
                } label: {
                    if saving { ProgressView().controlSize(.small) } else { Text(L("Сохранить…")) }
                }
                .disabled(saving || diagnostics.running)
            }
            .padding(.vertical, 2)
        }
        if !diagnostics.checks.isEmpty {
            Section {
                ForEach(diagnostics.checks) { check in
                    HStack(alignment: .top, spacing: 10) {
                        icon(check.verdict).frame(width: 18).padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.title)
                            if !check.detail.isEmpty { Footnote(text: check.detail) }
                            if let advice = check.advice {
                                Text(advice).font(.caption).foregroundStyle(Theme.amberText).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        if let millis = check.millis, millis > 300 {
                            Text(String(format: L("%.1f с"), Double(millis) / 1000)).font(.caption).monospacedDigit().foregroundStyle(.tertiary)
                        }
                    }
                }
            } footer: {
                HStack {
                    Spacer()
                    Button(copied ? L("Скопировано") : L("Скопировать отчёт")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(diagnostics.report, forType: .string)
                        copied = true
                    }
                    .disabled(diagnostics.running)
                }
            }
        }
    }

    private var headline: String {
        if diagnostics.running { return L("Проверяю…") }
        guard diagnostics.finished != nil else { return L("Проверка всех связей") }
        let summary = diagnostics.summary
        if summary.failed == 0 && summary.warnings == 0 { return L("Всё работает") }
        var parts: [String] = []
        if summary.failed > 0 { parts.append(L("не работает: %@", "\(summary.failed)")) }
        if summary.warnings > 0 { parts.append(L("стоит посмотреть: %@", "\(summary.warnings)")) }
        return parts.joined(separator: ", ").capitalizedFirst
    }

    @ViewBuilder
    private func icon(_ verdict: Diagnostics.Verdict) -> some View {
        switch verdict {
        case .running: ProgressView().controlSize(.mini)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.mint)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.amber)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.signal)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }
}

// MARK: О Cooldown

/// How to find your way: the tour, the setup assistant and the two ways in.
private struct HelpSection: View {
    var body: some View {
        Section {
            ActionRow(title: L("Как работает Cooldown"), detail: L("Короткий рассказ с картинками")) {
                Button(L("Открыть")) { TourWindow.shared.show() }
            }
            ActionRow(title: L("Мастер настройки"), detail: L("Установить и подключить Claude Code и Codex")) {
                Button(L("Открыть")) { SetupWindow.shared.show() }
            }
            LabeledContent(L("Открыть Cooldown")) {
                Text("⌃⌥C").font(.system(.body, design: .rounded).weight(.semibold)).foregroundStyle(.secondary)
            }
            LabeledContent(L("Быстрое меню")) { Text(L("Правый клик по значку")).foregroundStyle(.secondary) }
        } header: { Text(L("Помощь")) }
    }
}

private struct AboutPane: View {
    private var repo: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "CooldownUpdateRepo") as? String).flatMap { URL(string: "https://github.com/\($0)") }
    }

    var body: some View {
        Section {
            VStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
                Text("Cooldown").font(.system(size: 22, weight: .bold))
                Text(L("Версия %@", "\(GitHubUpdater.current)")).foregroundStyle(.secondary)
                Text(L("Лимиты, работа агентов и автопродолжение для Codex и Claude — в строке меню."))
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).font(.callout)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
        Section {
            if let repo { Link(destination: repo) { LabeledContent(L("Исходный код"), value: "GitHub") } }
            LabeledContent(L("Лицензия"), value: "MIT")
        }
    }
}

/// Quitting, alone at the very bottom of About: it changes no setting, so it sits apart and last.
/// A plain row, not a red button: it loses nothing and is undone by opening Cooldown again,
/// so it needs no warning (HIG: confirm only what can't be undone).
private struct QuitSection: View {
    var body: some View {
        Section {
            ActionRow(title: L("Выйти из Cooldown"), detail: L("Значок пропадёт из строки меню до следующего запуска.")) {
                Button(L("Выйти")) { NSApp.terminate(nil) }
            }
        }
    }
}

// MARK: Shared rows

private func chooseFile() -> String? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.showsHiddenFiles = true
    return panel.runModal() == .OK ? panel.url?.path : nil
}

private struct PathRow: View {
    let label: String
    let path: String?
    let choose: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                Text(path.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? L("не найдена"))
                    .font(.caption)
                    .foregroundStyle(path == nil ? Theme.amberText : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer()
            Button(L("Изменить…"), action: choose)
        }
    }
}

private struct HookRow: View {
    let agent: AgentHooks.Agent
    @State private var status: AgentHooks.Status = .off
    @State private var foreign: String?
    @State private var error: String?
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(agent == .claude ? L("Сигналы от Claude Code") : L("Сигналы от Codex"))
                        InfoButton(text: agent == .claude
                                   ? L("Claude Code сам сообщает Cooldown, что работает, закончил или спрашивает разрешение. Так его вопросы приходят карточками, пока вы в другом приложении; в самом Терминале он спрашивает как обычно. Cooldown добавляет в настройки Claude Code только свои записи (хуки), остальное не трогает.")
                                   : L("Codex сам сообщает Cooldown, что начал, закончил или спрашивает разрешение, — и Cooldown узнаёт об этом сразу. Cooldown добавляет в настройки Codex только свои записи (хуки), остальное не трогает."))
                    }
                    HStack(spacing: 5) {
                        Circle().fill(dot).frame(width: 7, height: 7)
                        Text(caption).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(status == .off ? L("Подключить") : L("Отключить")) { toggle() }
            }
            if case .needsTrust = status {
                Footnote(text: L("Codex включает новые сигналы только с вашего согласия. Откройте Codex: он попросит проверить новые хуки — разрешите те, что от Cooldown. Если Codex у вас в Терминале, наберите там /hooks."))
            }
            if let foreign {
                Footnote(text: L("Другая программа (%@) тоже отвечает на вопросы агента. Если карточки приходят дважды, отключите её или эту функцию.", Self.programName(foreign)))
            }
            if let error { Footnote(text: error) }
        }
        .onAppear { refresh() }
        .onReceive(timer) { _ in
            let fresh = AgentHooks.status(agent)
            if fresh != status { status = fresh }
            foreign = AgentHooks.foreignPermissionHook(agent)
        }
    }

    private func refresh() {
        status = AgentHooks.status(agent)
        foreign = AgentHooks.foreignPermissionHook(agent)
    }

    /// The other handler by a name a person knows: the app it belongs to (".../Application
    /// Support/NotchBuddy/nb-hook" → NotchBuddy, ".../Foo.app/..." → Foo), else the command's own name.
    static func programName(_ command: String) -> String {
        let parts = command.split(separator: "/").map(String.init)
        if let app = parts.first(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
        if let index = parts.firstIndex(of: "Application Support"), index + 1 < parts.count - 1 { return parts[index + 1] }
        let first = command.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            .split(whereSeparator: { $0 == " " || $0 == "\"" }).first.map(String.init) ?? command
        let name = (first as NSString).lastPathComponent
        return name.isEmpty ? command : name
    }

    private var dot: Color {
        switch status {
        case .off: return .secondary.opacity(0.5)
        case .on: return Theme.mint
        case .needsTrust: return Theme.amber
        }
    }

    private var caption: String {
        switch status {
        case .off: return L("Не подключены")
        case .on: return HookEventReader.shared.lastEvent[agent].map { L("Работают · последнее событие %@", "\(Format.relative($0))") } ?? L("Подключены")
        case .needsTrust: return L("Ждут вашего разрешения в Codex")
        }
    }

    private func toggle() {
        error = nil
        do {
            if status == .off { try AgentHooks.install(agent) } else { try AgentHooks.uninstall(agent) }
        } catch {
            self.error = error.localizedDescription
        }
        // The cache hook goes in and out with Claude Code's hooks.
        if agent == .claude { Task { await ClaudeCacheWatch.syncHook() } }
        refresh()
    }
}

/// Settings and Setup both turn the app into a regular one while open (a Dock icon, ⌘-Tab).
enum AppWindows {
    /// A window closed: back to a menu bar app only if no other titled window is still open.
    @MainActor static func leftClosed(_ closing: NSWindow?) {
        let open = NSApp.windows.contains { $0 !== closing && $0.isVisible && $0.styleMask.contains(.titled) }
        if !open { NSApp.setActivationPolicy(.accessory) }
    }
}

/// "Show sample cards", and "stop" while they are coming.
private struct SamplesButton: View {
    @ObservedObject private var toasts = ToastController.shared
    var body: some View {
        if toasts.showingExamples {
            Button(L("Остановить")) { toasts.stopExamples() }
        } else {
            Button(L("Показать")) { toasts.showExamples() }
        }
    }
}

/// Pictures only: a window that draws itself as the one in front (switches in colour, the
/// window buttons lit) without being made key, so it never takes focus from the person.
final class PictureWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

private struct PictureModeKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Drawn for a picture (see `SettingsWindow.makeForPicture`).
    var pictureMode: Bool {
        get { self[PictureModeKey.self] }
        set { self[PictureModeKey.self] = newValue }
    }
}

extension View {
    /// The system switch, or in a picture one drawn as in the window in front.
    /// `bare`: a switch with its label hidden (only the switch is drawn).
    func settingsSwitch(bare: Bool = false) -> some View { modifier(SettingsSwitch(bare: bare)) }
}

private struct SettingsSwitch: ViewModifier {
    let bare: Bool
    @Environment(\.pictureMode) private var picture
    func body(content: Content) -> some View {
        if picture { content.toggleStyle(PictureSwitch(bare: bare)) } else { content.toggleStyle(.switch) }
    }
}

/// Pictures only: a switch drawn as macOS draws one in the window in front. A window off screen is
/// never in front, and the system's own switches are then drawn grey.
private struct PictureSwitch: ToggleStyle {
    let bare: Bool
    func makeBody(configuration: Configuration) -> some View {
        let knob = ZStack(alignment: configuration.isOn ? .trailing : .leading) {
            Capsule().fill(configuration.isOn ? Color.accentColor : Color.primary.opacity(0.18))
            Circle().fill(.white).shadow(color: .black.opacity(0.25), radius: 1, y: 0.5).padding(2)
        }
        .frame(width: bare ? 26 : 32, height: bare ? 15 : 19)
        if bare {
            knob
        } else {
            HStack {
                configuration.label
                Spacer(minLength: 8)
                knob
            }
        }
    }
}
