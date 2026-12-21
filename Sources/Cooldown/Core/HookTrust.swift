import AppKit

/// Codex runs a new hook only after the person trusts it, and the ChatGPT app does not ask by
/// itself: until then Cooldown's cards and the check before a message silently do nothing.
/// So Cooldown says so, on a card and in its windows, and notices when it is done.
@MainActor
final class HookTrust: ObservableObject {
    static let shared = HookTrust()
    static let cardKey = "hook-trust"

    /// How many of Cooldown's hooks wait for trust in Codex.
    @Published private(set) var waiting = 0
    private var asked = false
    /// Pictures only.
    static var sample: Int?

    func refresh() {
        let now = Self.sample ?? AgentHooks.codexUntrusted
        if now != waiting { waiting = now }
    }

    /// On the half-minute tick: a card once per launch, gone by itself once the hooks are trusted.
    func check() {
        guard !AppModel.shared.isRenderMode, !AppModel.shared.demoActive else { return }
        refresh()
        if waiting == 0 {
            if asked { ToastController.shared.dismiss(key: Self.cardKey) }
            asked = false
            return
        }
        guard !asked, !SetupWindow.shared.isOpen else { return }
        asked = true
        ToastController.shared.show(ToastContent(
            key: Self.cardKey, kind: .attention, provider: .codex, title: L("Подтвердите хуки Cooldown в Codex"),
            body: L("Codex не запускает новые хуки, пока вы сами их не подтвердите. До этого не работают карточки с разрешениями и проверка VPN перед сообщением. Это займёт минуту, покажем где."),
            actions: [.openSetup], life: .sticky))
    }

    /// ChatGPT's settings: its link opens the window, the hooks page is one press further.
    static func openCodexSettings() {
        guard let app = CodexApp.url, let link = URL(string: "codex://settings") else { return }
        NSWorkspace.shared.open([link], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}
