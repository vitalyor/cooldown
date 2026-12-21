import AppKit
import SwiftUI

/// "Как работает Cooldown": a few pages with a drawing each, for someone who has never seen it.
/// Shown once (after the setup window, if that one opens), and again from Settings → General.
@MainActor
final class TourWindow: NSObject, NSWindowDelegate {
    static let shared = TourWindow()
    static let shownKey = "tourShown"
    private var window: NSWindow?

    func show(page: Int = 0) {
        UserDefaults.standard.set(true, forKey: Self.shownKey)
        if window == nil { window = make(page: page) }
        StatusController.shared?.close()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Once: on the first start, or the first start of a version that has the tour.
    func showIfNew() {
        guard !UserDefaults.standard.bool(forKey: Self.shownKey), !DemoController.shared.active else { return }
        show()
    }

    func make(page: Int = 0, onScreen: Bool = true) -> NSWindow {
        let controller = NSHostingController(rootView: TourView(page: page) { [weak self] in self?.window?.close() })
        let window = onScreen ? NSWindow(contentViewController: controller) : PictureWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.title = L("Как работает Cooldown")
        window.titlebarAppearsTransparent = true
        window.setContentSize(NSSize(width: 600, height: 620))
        window.isReleasedWhenClosed = false
        if onScreen { window.center() }
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        DispatchQueue.main.async {
            AppWindows.leftClosed(closing)
            if let closing, closing === self.window, !closing.isVisible { self.window = nil }
        }
    }
}

private struct TourPage {
    var title: String
    var text: [String]
    var art: Art
    var action: (label: String, run: () -> Void)? = nil

    enum Art { case hello, menuBar, card, reset, vpn, cache, done }
}

struct TourView: View {
    @State var page: Int
    let close: () -> Void
    @AppStorage(SettingsKey.guardEnabled, store: Settings.testDefaults) private var guardOn = false

    private var pages: [TourPage] {
        [
            TourPage(title: L("Cooldown присматривает за вашими AI-агентами"),
                     text: [L("Claude, Codex и Antigravity работают сами, а Cooldown подсказывает, когда нужно ваше участие: лимит кончается, агент закончил или ждёт разрешения, VPN отвалился."),
                            L("Здесь за минуту — что где находится. Проверить настройку можно в любой момент: Настройки → О Cooldown → «Мастер настройки».")],
                     art: .hello),
            TourPage(title: L("Лимиты — в строке меню"),
                     text: [L("У значка Cooldown по линии на каждого агента. Чем короче линия, тем меньше осталось; цвет меняется от зелёного к красному."),
                            L("Нажмите на значок — откроется окно с точными процентами, временем сброса и прогнозом. Правый клик — быстрое меню, ⌃⌥C — окно с клавиатуры.")],
                     art: .menuBar),
            TourPage(title: L("Карточки — когда нужно ваше участие"),
                     text: [L("В углу экрана появляется карточка: агент закончил, просит разрешения выполнить команду или упёрся в лимит. Отвечать можно прямо на ней, не переключаясь в окно агента."),
                            L("Карточка с пометкой «ждёт вас» не исчезнет, пока вы не ответите. «Открыть чат» переносит прямо в нужный разговор.")],
                     art: .card),
            TourPage(title: L("Лимит кончился — работа продолжится"),
                     text: [L("Когда лимит заканчивается, Cooldown запоминает, на чём остановился агент, и ждёт сброса."),
                            L("После сброса он сам продолжит сессии Claude Code, чаты Claude (нужен «Универсальный доступ») и диалоги Codex, подключённые на вкладке «Задачи». Если продолжить сам не сможет, пришлёт карточку с кнопкой «Продолжить».")],
                     art: .reset),
            TourPage(title: L("Защита от работы без VPN"),
                     text: [L("Anthropic, OpenAI и Google блокируют аккаунты, которыми пользуются из неподдерживаемых стран. Cooldown регулярно спрашивает сами сервисы, из какой страны они видят ваши запросы."),
                            L("Если VPN отвалился, Cooldown ставит агентов на паузу, а когда VPN вернётся, они продолжают с того же места. Это снижает риск, но не гарантирует, что аккаунт не заблокируют: решают сами сервисы."),
                            guardOn ? L("Защита уже включена.") : L("Защита выключена, пока вы её не включите.")],
                     art: .vpn,
                     action: guardOn ? (L("Настройки защиты"), { SettingsWindow.shared.show(.vpn) })
                                                   : (L("Включить защиту"), { GuardOnboarding.turnOn() })),
            TourPage(title: L("Длинный разговор с Claude Code дешевле продлить"),
                     text: [L("Claude Code держит длинный разговор наготове около часа. Если вернуться позже, он перечитает его целиком, а это в десятки раз дороже короткого сообщения."),
                            L("За 15 минут до этого Cooldown покажет карточку «вернуться будет дороже». «Продлить на час» отправит одно короткое сообщение — и Claude продержит разговор наготове ещё час. Не нужен — нажмите «Не нужно».")],
                     art: .cache),
            TourPage(title: L("Вот и всё"),
                     text: [L("Всё остальное — в настройках: правый клик по значку → «Настройки…». Если что-то не работает, кнопка «Проверить всё» в разделе «Дополнительно» проверит всё и подскажет, что сделать."),
                            L("Вернуться к этому рассказу: Настройки → О Cooldown → «Как работает Cooldown».")],
                     art: .done),
        ]
    }

    var body: some View {
        let pages = pages
        let index = min(max(0, page), pages.count - 1)
        let current = pages[index]
        VStack(spacing: 0) {
            TourArt(art: current.art)
                .frame(height: 230)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Theme.well))
                .padding(.horizontal, 24)
                .padding(.top, 36)
            VStack(alignment: .leading, spacing: 10) {
                Text(current.title).font(.system(size: 22, weight: .bold, design: .rounded))
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(current.text.enumerated()), id: \.offset) { _, line in
                    Text(line).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let action = current.action {
                    Button(action.label, action: action.run).padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 20)
            Spacer(minLength: 0)
            HStack {
                Button(L("Назад")) { withAnimation { page = index - 1 } }
                    .opacity(index == 0 ? 0 : 1).disabled(index == 0)
                Spacer()
                HStack(spacing: 7) {
                    ForEach(0..<pages.count, id: \.self) { dot in
                        Circle().fill(dot == index ? Color.primary.opacity(0.7) : Color.primary.opacity(0.18))
                            .frame(width: 7, height: 7)
                    }
                }
                .accessibilityLabel(L("Страница %@ из %@", "\(index + 1)", "\(pages.count)"))
                Spacer()
                if index == pages.count - 1 {
                    Button(L("Готово"), action: close).buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
                } else {
                    Button(L("Дальше")) { withAnimation { page = index + 1 } }.buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
        }
        .frame(width: 600, height: 620)
    }
}

// MARK: The drawings

private struct TourArt: View {
    let art: TourPage.Art

    var body: some View {
        switch art {
        case .hello: hello
        case .menuBar: menuBar
        case .card: card
        case .reset: reset
        case .vpn: vpn
        case .cache: cache
        case .done: done
        }
    }

    private var hello: some View {
        HStack(spacing: 26) {
            agent("Claude", Theme.tint(for: .claude), "sparkle")
            agent("Codex", Theme.tint(for: .codex), "chevron.left.forwardslash.chevron.right")
            agent("Antigravity", Theme.tint(for: .antigravity), "arrow.up.circle.fill")
        }
        .overlay(alignment: .top) {
            Image(systemName: "eye.circle.fill").font(.system(size: 40)).foregroundStyle(Theme.mint).offset(y: -66)
        }
        .offset(y: 24)
    }

    private func agent(_ name: String, _ color: Color, _ symbol: String) -> some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().fill(color.opacity(0.18)).frame(width: 64, height: 64)
                Image(systemName: symbol).font(.system(size: 26, weight: .semibold)).foregroundStyle(color)
            }
            Text(name).font(.callout.weight(.semibold))
        }
    }

    private var menuBar: some View {
        VStack(spacing: 18) {
            HStack(spacing: 14) {
                Spacer()
                Image(systemName: "wifi").foregroundStyle(.secondary)
                // Cooldown's icon: one line per agent.
                VStack(alignment: .leading, spacing: 3) {
                    line(Theme.tint(for: .codex), 0.75)
                    line(Theme.tint(for: .claude), 0.3)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.12)))
                Image(systemName: "battery.75percent").foregroundStyle(.secondary)
                Text("12:40").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
            .padding(.horizontal, 40)
            HStack(spacing: 30) {
                legend(Theme.tint(for: .codex), L("Codex: осталось 75%"))
                legend(Theme.tint(for: .claude), L("Claude: осталось 30%"))
            }
            .font(.callout)
        }
    }

    private func line(_ color: Color, _ share: Double) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(0.15)).frame(width: 46, height: 4)
            Capsule().fill(color).frame(width: 46 * share, height: 4)
        }
    }

    private func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 6) { Circle().fill(color).frame(width: 8, height: 8); Text(text).foregroundStyle(.secondary) }
    }

    private var card: some View {
        MiniCard(symbol: "hand.raised.fill", tint: Theme.amber, who: "Codex", title: L("Codex хочет выполнить команду"),
                 text: "swift test", buttons: [L("Разрешить"), L("Отклонить"), L("Открыть чат")])
    }

    private var reset: some View {
        HStack(spacing: 14) {
            step("gauge.with.dots.needle.0percent", Theme.signal, L("Лимит 0%"))
            arrow
            step("clock.fill", Theme.amber, L("Ждёт сброса"))
            arrow
            step("play.circle.fill", Theme.mint, L("«Продолжай»"))
        }
    }

    private var vpn: some View {
        VStack(spacing: 22) {
            HStack(spacing: 10) {
                node("laptopcomputer", L("Ваш Mac"), .secondary)
                arrow
                node("lock.shield.fill", "VPN", Theme.mint)
                arrow
                node("sparkle", "Claude", Theme.tint(for: .claude))
                Text(L("«Вижу: США»")).font(.caption.weight(.semibold)).foregroundStyle(Theme.mintText)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Theme.mint.opacity(0.15)))
            }
            HStack(spacing: 10) {
                node("laptopcomputer", L("Ваш Mac"), .secondary)
                Image(systemName: "xmark.octagon.fill").font(.title2).foregroundStyle(Theme.signal)
                Text(L("VPN отвалился — агенты на паузе, ничего не уходит")).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var cache: some View {
        MiniCard(symbol: "hourglass", tint: Theme.cobalt, who: "Claude", title: L("«Мой проект»: после 15:42 вернуться будет дороже"),
                 text: L("Если вернуться позже, Claude перечитает весь разговор заново."), buttons: [L("Продлить на час"), L("Не нужно")])
    }

    private var done: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(Theme.mint)
            HStack(spacing: 18) {
                hint("cursorarrow.click.2", L("Правый клик — меню"))
                hint("keyboard", "⌃⌥C")
                hint("stethoscope", L("Диагностика"))
            }
        }
    }

    private func hint(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.callout).foregroundStyle(.secondary)
    }

    private var arrow: some View { Image(systemName: "arrow.right").foregroundStyle(.tertiary) }

    private func step(_ symbol: String, _ color: Color, _ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(color)
            Text(text).font(.callout.weight(.semibold))
        }
        .frame(width: 110)
    }

    private func node(_ symbol: String, _ text: String, _ color: Color) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(color)
            Text(text).font(.caption.weight(.semibold))
        }
    }
}

/// A card as Cooldown draws one, small and still.
private struct MiniCard: View {
    let symbol: String
    let tint: Color
    let who: String
    let title: String
    let text: String
    let buttons: [String]

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(tint.opacity(0.18)).frame(width: 36, height: 36)
                Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(who).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(L("ждёт вас")).font(.caption2.weight(.semibold)).foregroundStyle(tint)
                }
                Text(title).font(.callout.weight(.semibold))
                Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                HStack(spacing: 6) {
                    ForEach(Array(buttons.enumerated()), id: \.offset) { index, label in
                        Text(label).font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Capsule().fill(index == 0 ? tint.opacity(0.85) : Color.primary.opacity(0.1)))
                            .foregroundStyle(index == 0 ? Color.white : Color.primary)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .frame(width: 380, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.08)))
    }
}
