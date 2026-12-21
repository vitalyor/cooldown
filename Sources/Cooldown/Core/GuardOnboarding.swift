import Foundation

/// Getting the VPN guard decided. Left to the person, it is never found: on a Mac set to a country
/// where Claude and ChatGPT work only through a VPN it is turned on by itself (with a card that
/// says so and how to turn it off); anywhere else a card asks, again and again, until it is
/// turned on or the person says no VPN is needed.
@MainActor
enum GuardOnboarding {
    static let askKey = "guard-ask"
    static let autoKey = "guard-auto"
    private static var lastAsked: Date?
    /// Turned on by itself at this launch; the card about it is still to come.
    private static var announceAuto = false
    private static var autoProblem: String?

    /// The Mac's region (System Settings → Language & Region), not its time zone: a zone may be
    /// set to the VPN's country on purpose.
    static var region: String? { Locale.current.region?.identifier.uppercased() }

    /// A region where the services are not offered: without a VPN there is nothing to wait for.
    nonisolated static func needsVPN(region: String?, forbidden: Set<String>) -> Bool {
        region.map { forbidden.contains($0) } ?? false
    }

    /// At launch, before Cooldown asks any service anything: where the services are blocked the guard
    /// goes on at once, and on a new install Cooldown stays silent until the question is answered.
    static func launch() {
        guard Settings.guardUndecided, !AppModel.shared.isRenderMode else { return }
        if needsVPN(region: region, forbidden: Settings.guardForbidden) {
            autoProblem = RouteGuard.setEnabled(true)
            announceAuto = true
            AgentActivity.trace("guard: turned on by itself for region \(region ?? "?")\(autoProblem.map { " — " + $0 } ?? "")")
        } else if !SetupWindow.finished {
            RouteGuard.holdsUntilDecision = true
        }
    }

    /// On the half-minute tick (the first one comes half a minute after launch).
    static func check(now: Date = Date()) {
        // The setup window asks the same, larger: no card over it.
        guard !AppModel.shared.isRenderMode, !AppModel.shared.demoActive, !SetupWindow.shared.isOpen else { return }
        if announceAuto, Settings.guardEnabled {
            announceAuto = false
            ToastController.shared.show(ToastContent(
                key: autoKey, kind: .attention, provider: nil, title: L("Защита VPN включена"),
                body: autoProblem ?? L("Mac настроен на страну, где Claude и ChatGPT работают только через VPN. Если VPN отвалится, Cooldown поставит агентов на паузу, чтобы сервисы не увидели ваш настоящий адрес. Пока VPN работает, ничего не меняется."),
                actions: [.openSettings(.vpn), .guardNotNeeded], life: .sticky))
            return
        }
        guard Settings.guardUndecided else { return }
        // Each launch, then twice a day, while the question stays open.
        guard now.timeIntervalSince(lastAsked ?? .distantPast) > 12 * 3600 else { return }
        lastAsked = now
        ToastController.shared.show(ToastContent(
            key: askKey, kind: .attention, provider: nil, title: L("Заходите в Claude или ChatGPT через VPN?"),
            body: L("Тогда включите защиту VPN. Без неё запрос агента может уйти мимо VPN, если тот отвалится или ещё не подключился, и сервис увидит ваш настоящий адрес. С защитой агенты подождут, пока VPN вернётся."),
            actions: [.guardOn, .guardNotNeeded], life: .sticky))
    }

    static func turnOn() {
        let problem = RouteGuard.setEnabled(true)
        announceAuto = false
        ToastController.shared.dismiss(key: askKey)
        // The setup window shows the result itself.
        if SetupWindow.shared.isOpen, problem == nil { return }
        ToastController.shared.show(ToastContent(
            key: autoKey, kind: .info, provider: nil,
            title: problem == nil ? L("Защита VPN включена") : L("Защита VPN включена не полностью"),
            body: problem ?? L("Если VPN отвалится, агенты подождут, пока он вернётся. Настройки — в разделе «Защита VPN»."),
            actions: [.openSettings(.vpn)], life: .auto(problem == nil ? 10 : 30)))
    }

    static func notNeeded() {
        if Settings.guardEnabled { _ = RouteGuard.setEnabled(false) }
        Settings.set(true, forKey: SettingsKey.guardDecided)
        ToastController.shared.dismiss(key: askKey)
        ToastController.shared.dismiss(key: autoKey)
        announceAuto = false
        guard RouteGuard.holdsUntilDecision else { return }
        RouteGuard.holdsUntilDecision = false
        Task {
            await AgentSetup.shared.refresh()
            await AppModel.shared.refreshLimits()
        }
    }
}
