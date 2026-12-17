import AppKit
import Foundation
import UserNotifications

/// "Check everything": each link of the chain tried for real, with a plain verdict and what to do.
/// The report names no files of the person beyond the tools Cooldown uses, with the home folder
/// written as ~.
@MainActor
final class Diagnostics: ObservableObject {
    static let shared = Diagnostics()

    enum Verdict { case running, ok, warning, failed, skipped }

    struct Check: Identifiable {
        let id: String
        var title: String
        var verdict: Verdict = .running
        var detail = ""
        var advice: String?
        var millis: Int?
    }

    @Published private(set) var checks: [Check] = []
    @Published private(set) var running = false
    @Published private(set) var finished: Date?
    /// The chat title the window check saw: left out of the copied report.
    private var seenChat: String?

    var summary: (ok: Int, warnings: Int, failed: Int) {
        (checks.filter { $0.verdict == .ok }.count, checks.filter { $0.verdict == .warning }.count, checks.filter { $0.verdict == .failed }.count)
    }

    private func set(_ id: String, _ verdict: Verdict, _ detail: String, advice: String? = nil, since start: Date? = nil) {
        guard let index = checks.firstIndex(where: { $0.id == id }) else { return }
        checks[index].verdict = verdict
        checks[index].detail = Self.private(detail)
        checks[index].advice = advice
        checks[index].millis = start.map { Int(Date().timeIntervalSince($0) * 1000) }
    }

    /// The home folder as ~, so a report can be shared.
    static func `private`(_ text: String) -> String {
        text.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    func run() {
        guard !running else { return }
        running = true
        finished = nil
        let plan: [(String, String)] = [
            ("codex-app", L("Приложение Codex")), ("codex-ipc", L("Связь с окнами Codex")), ("codex-limits", L("Лимиты Codex")),
            ("codex-hooks", L("Сигналы от Codex")), ("autoresume", L("Автопродолжение")),
            ("claude-binary", "Claude Code"), ("claude-usage", L("Лимиты Claude")), ("claude-hooks", L("Сигналы от Claude Code")),
            ("claude-window", L("Окно Claude Desktop")), ("notifications", L("Уведомления")), ("updates", L("Обновления с GitHub")),
            ("selftest", L("Правила безопасности")),
        ]
        checks = plan.map { Check(id: $0.0, title: $0.1) }
        Task {
            await codex()
            await claude()
            await system()
            running = false
            finished = Date()
        }
    }

    private func codex() async {
        var start = Date()
        if let url = CodexApp.url {
            do {
                try CodexApp.checkVersion()
                set("codex-app", .ok, (url.path as NSString).abbreviatingWithTildeInPath, since: start)
            } catch {
                set("codex-app", .failed, error.localizedDescription, advice: L("Обновите приложение Codex."), since: start)
            }
        } else {
            set("codex-app", .warning, L("Не установлено"), advice: L("Без приложения Codex не работают автопродолжение и карточки запросов; лимиты читаются через codex."))
        }

        start = Date()
        if !CodexApp.isRunning {
            set("codex-ipc", .skipped, L("Codex не запущен — проверю, когда он будет открыт."))
        } else {
            let result: Result<Void, Error> = await Task.detached {
                Result {
                    let connection = CodexIPCConnection(timeout: 5)
                    defer { connection.close() }
                    do { try connection.open() } catch { if !CodexQueue.supported() { throw error } }
                }
            }.value
            switch result {
            case .success: set("codex-ipc", .ok, L("Подключение есть") + (CodexRequestWatcher.shared.live ? L(", запросы видны") : ""), since: start)
            case .failure(let error): set("codex-ipc", .failed, error.localizedDescription, advice: L("Перезапустите приложение Codex."), since: start)
            }
        }

        start = Date()
        // The VPN guard says the route is wrong: no request to OpenAI, not even for a check.
        if !RouteGuard.allows(.codex) {
            set("codex-limits", .skipped, L("Защита VPN сейчас не пускает запросы к Codex"))
        } else { do {
            let snapshot = try await CodexLimits.fetch(binaryOverride: Settings.codexPath)
            let left = snapshot.session.map { L("осталось %@", "\(Format.percent($0.remainingPercent))") } ?? L("окно не начато")
            set("codex-limits", .ok, left, since: start)
        } catch {
            set("codex-limits", .failed, error.localizedDescription, advice: L("Проверьте, что codex вошёл в аккаунт (codex login) и есть сеть."), since: start)
        } }

        switch AgentHooks.status(.codex) {
        case .off: set("codex-hooks", .warning, L("Не подключены"), advice: L("Подключите в «Настройки → Codex»: Cooldown будет узнавать о работе Codex сразу, а не с опозданием."))
        case .on: set("codex-hooks", .ok, HookEventReader.shared.lastEvent[.codex].map { L("Последнее событие %@", "\(Format.relative($0))") } ?? L("Подключены"))
        case .needsTrust(let count): set("codex-hooks", .warning, L("%@ ждут разрешения в Codex", "\(count)"), advice: L("Разрешите хуки Cooldown: в ChatGPT «Настройки → Хуки → Доверять», в Терминале — команда /hooks."))
        }

        let watches = AppModel.shared.watches
        let uncertain = watches.filter { $0.status == "uncertain" }.count
        set("autoresume", uncertain > 0 ? .warning : .ok,
            L("Под наблюдением %@ из %@", "\(watches.filter(\.enabled).count)", "\(watches.count)") + (uncertain > 0 ? L(", неподтверждённых отправок: %@", "\(uncertain)") : ""),
            advice: uncertain > 0 ? L("Посмотрите эти задачи в Codex: повторно Cooldown их не отправит.") : nil)
    }

    private func claude() async {
        var start = Date()
        guard let binary = ClaudePaths.binary(override: Settings.claudePath) else {
            set("claude-binary", .warning, L("Не найден"), advice: L("Установите Claude Code или откройте вкладку Code в Claude Desktop один раз."))
            set("claude-usage", .skipped, L("Нужен Claude Code"))
            set("claude-hooks", .skipped, L("Нужен Claude Code"))
            await window()
            return
        }
        // With its PATH and a time limit (a hanging tool must not hang the check).
        let version = await AgentSetup.capture(binary, ["--version"], timeout: 10).output
            .trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? ""
        set("claude-binary", version.isEmpty ? .warning : .ok,
            (version.isEmpty ? "" : version + " · ") + (binary.path as NSString).abbreviatingWithTildeInPath, since: start)

        start = Date()
        if Settings.claudeUsageCLI, !RouteGuard.allows(.claude) {
            set("claude-usage", .skipped, L("Защита VPN сейчас не пускает запросы к Claude"))
        } else if Settings.claudeUsageCLI {
            do {
                let snapshot = try await ClaudeUsageCLI.shared.read(binary: binary, force: true)
                let left = snapshot.session.map { L("осталось %@", "\(Format.percent($0.remainingPercent))") } ?? L("окно не начато")
                set("claude-usage", .ok, "/usage: " + left, since: start)
            } catch let error as ClaudeUsageCLI.UsageError where error == .rateLimited || error == .serverFailed {
                // Claude's server limits how often limits may be asked for, or failed for a moment:
                // nothing is broken. The reading Cooldown already has is what the window shows.
                if let last = AppModel.shared.claude.snapshot, Date().timeIntervalSince(last.fetchedAt) < 30 * 60 {
                    let left = last.session.map { L("осталось %@", "\(Format.percent($0.remainingPercent))") } ?? L("окно не начато")
                    set("claude-usage", .ok, L("%@ · данные %@; сервер Claude просит пока не спрашивать снова", left, Format.relative(last.fetchedAt)), since: start)
                } else {
                    set("claude-usage", .warning, error.localizedDescription,
                        advice: L("Это временно: Claude не даёт спрашивать лимиты слишком часто. Повторите проверку через несколько минут."), since: start)
                }
            } catch {
                set("claude-usage", .failed, error.localizedDescription, advice: (error as? ClaudeUsageCLI.UsageError) == .firstRun
                    ? L("Откройте вкладку Claude в Cooldown и нажмите «Открыть в Терминале».")
                    : (error as? ClaudeUsageCLI.UsageError) == .apiBilling
                    ? L("Откройте вкладку Claude в Cooldown и нажмите «Войти через подписку».")
                    : L("Запустите claude в Терминале и проверьте вход; затем повторите проверку."), since: start)
            }
        } else {
            set("claude-usage", .skipped, L("Чтение через Claude Code выключено"))
        }

        switch AgentHooks.status(.claude) {
        case .off: set("claude-hooks", .warning, L("Не подключены"), advice: L("Подключите в «Настройки → Claude»: Cooldown увидит работу Claude Code и принесёт его запросы в карточки."))
        default:
            let update = AgentHooks.needsUpdate(.claude)
            set("claude-hooks", update ? .warning : .ok,
                update ? L("Нет хука разрешений") : (HookEventReader.shared.lastEvent[.claude].map { L("Последнее событие %@", "\(Format.relative($0))") } ?? L("Подключены")),
                advice: update ? L("Отключите и снова подключите сигналы в «Настройки → Claude».") : nil)
        }
        await window()
    }

    private func window() async {
        let start = Date()
        guard let app = ClaudeSender.claudeApp else { set("claude-window", .skipped, L("Claude Desktop не запущен")); return }
        guard ClaudeSender.hasPermission else {
            set("claude-window", .failed, L("Нет «Универсального доступа»"), advice: L("«Настройки → Основные → Готовность» → «Исправить»."))
            return
        }
        let pid = app.processIdentifier
        let chat: String? = await Task.detached {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            for window in (ClaudeSender.value(root, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
                var stack = [window]
                var visited = 0
                while let element = stack.popLast(), visited < 4000 {
                    visited += 1
                    if let chat = ClaudeSender.chat(of: element) { return chat.title }
                    stack.append(contentsOf: ClaudeSender.children(element))
                }
            }
            return nil
        }.value
        seenChat = chat
        // No chat open (the Code tab, the start page) is not a fault: like Codex not running, it is
        // checked again when there is one.
        set("claude-window", chat == nil ? .skipped : .ok,
            chat.map { L("Виден чат «%@»", "\($0)") } ?? L("Окно читается; сейчас не открыт ни один чат — проверю, когда откроете."),
            since: start)
    }

    private func system() async {
        // Notification settings exist only for an app bundle (not a bare build run from the command line).
        if Bundle.main.bundleURL.pathExtension == "app" {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            set("notifications", allowed ? .ok : .warning, allowed ? L("Разрешены") : L("Выключены в Системных настройках"),
                advice: allowed ? nil : L("Без них Cooldown не сможет сообщить, когда экран заблокирован."))
        } else {
            set("notifications", .skipped, "not an app bundle")
        }

        var start = Date()
        let updater = GitHubUpdater.shared
        await updater.check(manual: true, announce: false)
        if let available = updater.available {
            set("updates", .warning, L("Доступна %@, установлена %@", "\(available.version)", "\(GitHubUpdater.current)"), advice: L("«Настройки → О Cooldown»."), since: start)
        } else if let state = updater.state, state.contains(L("Нет связи")) || state.contains(L("Не удалось")) {
            set("updates", .failed, state, since: start)
        } else {
            set("updates", .ok, L("Установлена последняя %@", "\(GitHubUpdater.current)"), since: start)
        }

        start = Date()
        let failures = SelfTest.run()
        set("selftest", failures.isEmpty ? .ok : .failed,
            failures.isEmpty ? L("Все проверки пройдены") : failures.joined(separator: "; "),
            advice: failures.isEmpty ? nil : L("Пришлите этот отчёт разработчику."), since: start)
    }

    /// Plain text for copying.
    var report: String {
        var lines = ["Cooldown \(GitHubUpdater.current) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
                     L("Проверено: %@", "\((finished ?? Date()).formatted(Format.zoned(.dateTime.day().month(.abbreviated).hour().minute())))"), ""]
        for check in checks {
            let mark: String
            switch check.verdict {
            case .ok: mark = "✓"
            case .warning: mark = "!"
            case .failed: mark = "✗"
            case .skipped: mark = "–"
            case .running: mark = "…"
            }
            // The chat seen in Claude Desktop is the person's own: the report is meant to be shared.
            let detail = seenChat.flatMap { $0.isEmpty ? nil : $0 }.map { check.detail.replacingOccurrences(of: $0, with: "…") } ?? check.detail
            var line = "\(mark) \(check.title): \(detail)"
            if let millis = check.millis, millis > 300 { line += L(" (%@ мс)", "\(millis)") }
            lines.append(line)
            if let advice = check.advice { lines.append("    → \(advice)") }
        }
        return lines.joined(separator: "\n")
    }
}
