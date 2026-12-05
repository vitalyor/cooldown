import AppKit
import UserNotifications

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    private var available = false
    static let claudeCategory = "claude-reset"
    static let continueAction = "continue"
    static let openAction = "open"

    func setup() {
        guard Bundle.main.bundleIdentifier != nil, !CommandLine.arguments.contains("--snapshot") else { return }
        available = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let proceed = UNNotificationAction(identifier: Self.continueAction, title: L("Продолжить"), options: [.foreground])
        let open = UNNotificationAction(identifier: Self.openAction, title: L("Открыть Claude"), options: [.foreground])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.claudeCategory, actions: [proceed, open],
                                                                 intentIdentifiers: [])])
    }

    func post(id: String, title: String, body: String, opensClaude: Bool = false, demo: Bool = false,
              toast: ToastContent? = nil, record: Bool = true) {
        guard available else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if record && !demo {
                    EventLog.shared.add(CooldownEvent(kind: Self.eventKind(toast?.kind, opensClaude: opensClaude),
                                                      provider: toast?.provider, title: title, body: body,
                                                      threadId: toast?.threadId))
                }
                if !demo {
                    PhoneLink.shared.forward(toast ?? ToastContent(key: id, kind: opensClaude ? .reset : .info, provider: opensClaude ? .claude : nil,
                                                                   title: title, body: body,
                                                                   actions: opensClaude ? [.continueClaude(demo: false)] : [],
                                                                   life: opensClaude ? .sticky : .auto(8)))
                }
            }
            // Quiet hours: it is in the feed; the morning summary will mention it.
            if !demo, MainActor.assumeIsolated({ QuietHours.active }) { return }
        }
        // At the Mac: a card under the menu bar icon. Away (screen locked): a normal notification.
        if Thread.isMainThread, MainActor.assumeIsolated({ ToastController.shared.canShow }) {
            let card = toast ?? ToastContent(key: id, kind: opensClaude ? .reset : .info, provider: nil, title: title, body: body,
                                             actions: opensClaude ? [.continueClaude(demo: demo), .openClaude] : [.openPanel],
                                             life: opensClaude ? .sticky : .auto(8))
            MainActor.assumeIsolated { ToastController.shared.show(card) }
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if opensClaude {
            content.userInfo = ["open": "claude", "demo": demo]
            content.categoryIdentifier = Self.claudeCategory
        } else if let link = toast?.actions.lazy.compactMap({ $0.link }).first {
            // A click on it opens the chat the card is about, as the card's own button does.
            content.userInfo = ["link": link.absoluteString]
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// Only the system notification: for a card that could not be shown at the Mac.
    func system(id: String, title: String, body: String) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// A card answered or closed: its system notifications (ids start with its key) go away too.
    static func withdraw(prefix: String) {
        // Outside the app bundle (unit tests, command-line runs) there is no notification center.
        guard Bundle.main.bundleURL.pathExtension == "app", !CommandLine.arguments.contains("--snapshot") else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            let ids = delivered.map(\.request.identifier).filter { $0.hasPrefix(prefix) }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    @MainActor
    private static func eventKind(_ kind: ToastContent.Kind?, opensClaude: Bool) -> CooldownEvent.Kind {
        switch kind {
        case .reset?: return .reset
        case .finished?: return .finished
        case .attention?: return .attention
        case .warning?: return .failure
        case .waiting?: return .waiting
        default: return opensClaude ? .reset : .info
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.content.userInfo["open"] as? String == "claude" {
            if response.actionIdentifier == Self.continueAction,
               response.notification.request.content.userInfo["demo"] as? Bool == true {
                Task { @MainActor in
                    Notifier.shared.post(id: "demo-sent-\(Date().timeIntervalSince1970)", title: L("Демо · Ничего не отправлено"),
                                         body: L("В обычном режиме Cooldown сейчас вывел бы Claude вперёд и отправил в открытый чат: «%@»", "\(ClaudeSender.text)"))
                }
            } else if response.actionIdentifier == Self.continueAction {
                // The person pressed "Продолжить": one message, sent because they asked for it —
                // and only while the reset it was about is still open (a notification can sit in
                // Notification Center for days; the chat may have long gone on by then).
                Task { @MainActor in
                    guard ToastController.shared.isShowing("reset-claude") || PhoneLink.shared.hasCard("reset-claude") else {
                        ClaudeApp.open()
                        return
                    }
                    do {
                        let chat = ClaudeSender.pendingChat
                        try await ClaudeSender.continueChat(chat, onlyIfStopped: chat == nil)
                        // Done from the notification: the card (and the phone's button) must not send it again.
                        ToastController.shared.dismiss(key: "reset-claude")
                    } catch {
                        Notifier.shared.post(id: "send-\(Date().timeIntervalSince1970)", title: L("Не отправлено"),
                                             body: error.localizedDescription)
                    }
                }
            } else {
                DispatchQueue.main.async { ClaudeApp.open() }
            }
        } else if let link = (response.notification.request.content.userInfo["link"] as? String).flatMap(URL.init(string:)) {
            DispatchQueue.main.async { NSWorkspace.shared.open(link) }
        }
        completionHandler()
    }
}
