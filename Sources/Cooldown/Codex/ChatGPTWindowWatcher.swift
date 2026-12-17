import AppKit
import ApplicationServices

/// Work chats in the ChatGPT app run on OpenAI's servers and only borrow this Mac: no session
/// file, no hook, nothing in Codex's databases says that one is working. The app's window does:
/// a running chat carries a "Working" mark in the sidebar, whichever chat is open. Read through
/// Accessibility, like Claude Desktop's window; only chat names and these marks are used.
@MainActor
final class ChatGPTWindowWatcher {
    static let shared = ChatGPTWindowWatcher()

    private var timer: Timer?
    private var turns = ChatGPTTurns()
    private var tick = 0
    private var reading = false

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in ChatGPTWindowWatcher.shared.poll() }
        }
    }

    private func poll() {
        tick += 1
        guard Settings.watchChatGPTWindow, ClaudeSender.hasPermission, !AppModel.shared.demoActive,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: CodexApp.bundleId).first else {
            if !turns.working.isEmpty { AgentActivity.shared.replace(.codex, source: .window, with: []) }
            turns = ChatGPTTurns()
            return
        }
        // Every 3 s while ChatGPT is in front or works; otherwise every 9 s is enough to notice.
        guard app.isActive || !turns.working.isEmpty || tick % 3 == 0, !reading else { return }
        reading = true
        let pid = app.processIdentifier
        Task.detached(priority: .utility) {
            var look = Self.read(pid: pid)
            // Codex's own conversations are in the sidebar too; their files and hooks report them.
            if !look.running.isEmpty {
                let local = (CodexThreadIndex.updated(since: Date().addingTimeInterval(-86_400)) ?? []).map(\.title)
                look.local = look.running.filter { name in local.contains { $0 == name || $0.hasPrefix(name) } }
            }
            let seen = look
            await MainActor.run {
                ChatGPTWindowWatcher.shared.reading = false
                ChatGPTWindowWatcher.shared.apply(seen)
            }
        }
    }

    private func apply(_ look: ChatGPTLook) {
        let activity = AgentActivity.shared
        for event in turns.apply(look, now: Date()) {
            switch event {
            case .started(let name, let since):
                activity.started(.codex, key: Self.key(name), title: name, source: .window, at: since)
            case .finished(let name, let turn, let end):
                activity.finished(.codex, key: Self.key(name), title: name, message: "",
                                  duration: turn.sawStart ? end.timeIntervalSince(turn.since) : nil, source: .window,
                                  opener: .none, at: end, startUnknown: !turn.sawStart)
            }
        }
        for name in turns.working.keys {
            if look.waiting.contains(name) {
                activity.waiting(.codex, key: Self.key(name), title: name, reason: L("Codex просит разрешение."), opener: .none)
            } else {
                activity.touch(.codex, key: Self.key(name))
            }
        }
        activity.replace(.codex, source: .window, with: Set(turns.working.keys.map(Self.key)))
    }

    private static func key(_ name: String) -> String { "chatgpt:" + name }

    // MARK: The window

    nonisolated private static func read(pid: pid_t) -> ChatGPTLook {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 2)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var look = ChatGPTLook()
        for window in (ClaudeSender.value(root, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            var rows: Set<String> = [], running: Set<String> = [], waiting: Set<String> = []
            var stop = false
            // Each element with the sidebar row it sits in: a button of a list, named after its chat.
            var stack: [(element: AXUIElement, listed: Bool, row: String?)] = [(window, false, nil)]
            var visited = 0
            while let (element, listed, row) = stack.popLast(), visited < 8000 {
                visited += 1
                let values = ClaudeSender.values(element, [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute, kAXValueAttribute])
                let words = [values[1], values[2], values[4]].compactMap { $0 as? String }.filter { !$0.isEmpty }
                let role = values[0] as? String
                var inside = row
                if role == "AXButton", row == nil, let name = words.first {
                    if listed { inside = name; rows.insert(name) } else if stopLabels.contains(name) { stop = true }
                } else if let row, words.contains(where: waitingLabels.contains) {
                    waiting.insert(row)
                } else if let row, words.contains(where: runningLabels.contains) {
                    running.insert(row)
                }
                stack.append(contentsOf: ((values[3] as? [AXUIElement]) ?? []).map { ($0, listed || role == "AXList", inside) })
            }
            look.add(rows: rows, running: running, waiting: waiting, open: ClaudeSender.value(window, kAXTitleAttribute) as? String, stop: stop)
        }
        return look
    }

    /// The app's own words, in each of its languages (message `taskRow.working`).
    nonisolated private static let runningLabels: Set<String> = [
        "A trabalhar", "Arbeider", "Arbejder", "Arbetar", "Bezig", "Darbojas", "En cours", "En procés", "Folyamatban", // l10n:skip
        "Gumagana", "In Bearbeitung", "In elaborazione", "Inaendelea", "Käynnissä", "Po punon", "Prebieha", "Probíhá", // l10n:skip
        "Procesando", "Processando", "Sedang berjalan", "Sedang diproses", "Shaqaynaya", "Töötab", "U tijeku", "U toku", // l10n:skip
        "V teku", "Vykdoma", "W toku", "Working", "Çalışıyor", "Í vinnslu", "În curs", "Đang xử lý", "Σε εξέλιξη", // l10n:skip
        "Ажиллаж байна", "В процес на изпълнение", "Виконується", "Во тек", "Выполняется", "Орындалуда", "У току", // l10n:skip
        "Աշխատում է", "جاري العمل", "در حال اجرا", "کام جاری ہے", "काम जारी है", "काम सुरू आहे", "কাজ চলছে", "ਕੰਮ ਜਾਰੀ ਹੈ", // l10n:skip
        "કામ ચાલુ છે", "செயல்படுகிறது", "పని జరుగుతోంది", "ಕಾರ್ಯನಿರ್ವಹಿಸುತ್ತಿದೆ", "പ്രവർത്തിക്കുന്നു", "กำลังทำงาน", // l10n:skip
        "လုပ်ဆောင်နေသည်", "მიმდინარეობს", "በመሥራት ላይ", "処理中", "处理中", "處理中", "작업 중", // l10n:skip
    ]
    /// A chat that waits for an approval or an answer has not finished.
    nonisolated private static let waitingLabels: Set<String> = [
        "A aguardar aprovação", "Action utilisateur requise", "Aguardando aprovação", "Aguardando informações", // l10n:skip
        "Approbation requise", "Awaiting approval", "Eingabe erforderlich", "En attente d’approbation", // l10n:skip
        "Genehmigung ausstehend", "Genehmigung erforderlich", "In attesa di approvazione", "Intervention requise", // l10n:skip
        "Needs approval", "Needs input", "Pendiente de aprobación", "Requer aprovação", "Requer intervenção", // l10n:skip
        "Requiere aprobación", "Requiere tu intervención", "Requiere tu respuesta", "Richiede input", "Ожидает одобрения", // l10n:skip
        "Очікує схвалення", "Потребує схвалення", "Потрібно ввести дані", "Требуется ввод", "Требуется одобрение", "入力が必要", // l10n:skip
        "待审批", "待批准", "待核准", "承認が必要", "承認待ち", "等待批准", "等待核准", "需要用户输入", "需要輸入", "승인 대기 중", "승인 필요", "입력 필요", // l10n:skip
    ]
    /// The message box's stop button, for a window with its sidebar closed.
    nonisolated private static let stopLabels: Set<String> = [
        "Apturēt", "Arrêter", "Atura", "Berhenti", "Detener", "Durdur", "Hentikan", "Interrompi", "Itigil", "Jooji", // l10n:skip
        "Leállítás", "Ndalo", "Ngừng", "Oprește", "Parar", "Peata", "Pysäytä", "Simamisha", "Sitisha", "Stop", "Stopp", // l10n:skip
        "Stoppa", "Stoppen", "Stöðva", "Sustabdyti", "Ustavi", "Zastavit", "Zastaviť", "Zatrzymaj", "Zaustavi", "Διακοπή", // l10n:skip
        "Запри", "Заустави", "Зогсоох", "Зупинити", "Остановить", "Спиране", "Тоқтату", "Դադարեցնել", "إيقاف", "توقف", "روکیں", // l10n:skip
        "थांबवा", "रोकें", "বন্ধ করুন", "ਰੋਕੋ", "બંધ કરો", "நிறுத்து", "நிறுத்தும்", "నిలిపివేయి", "ನಿಲ್ಲಿಸಿ", "നിർത്തുക", // l10n:skip
        "หยุด", "ရပ်ရန်", "გაჩერება", "ለማቆም", "አቁም", "停止", "중지", // l10n:skip
    ]
}

/// What the ChatGPT windows show: names of chats at work, and of chats seen at rest.
struct ChatGPTLook: Sendable {
    var running: Set<String> = []
    var idle: Set<String> = []
    /// Of the running ones, those waiting for the person.
    var waiting: Set<String> = []
    /// The chat open in a window, by the window's title.
    var open: Set<String> = []
    /// Of the running ones, Codex's own conversations (reported by their files and hooks).
    var local: Set<String> = []

    /// One window. The sidebar is trusted first; the stop button counts for the open chat only
    /// when the sidebar does not show it.
    mutating func add(rows: Set<String>, running marked: Set<String>, waiting asked: Set<String> = [], open: String?, stop: Bool) {
        running.formUnion(marked)
        running.formUnion(asked)
        waiting.formUnion(asked)
        idle.formUnion(rows)
        if let open, !open.isEmpty { self.open.insert(open) }
        if let open, !open.isEmpty, !rows.contains(open) {
            if stop { running.insert(open) } else { idle.insert(open) }
        }
        idle.subtract(running)
    }
}

/// The turns going on in ChatGPT, from one look at the window to the next.
struct ChatGPTTurns {
    struct Turn: Equatable {
        var since: Date
        var sawStart: Bool
        /// Seen at rest since: a mark gone for one look may be the list redrawing.
        var idle: Date?
        var missed = 0
    }
    enum Event: Equatable { case started(String, since: Date), finished(String, Turn, at: Date) }

    private(set) var working: [String: Turn] = [:]
    private var first = true
    /// Every chat name of the look before.
    private var names: Set<String> = []

    mutating func apply(_ look: ChatGPTLook, now: Date) -> [Event] {
        var events: [Event] = []
        for name in look.local { working[name] = nil }
        let running = look.running.subtracting(look.local)
        let all = look.running.union(look.idle)
        // ChatGPT names a chat while it works, and often again as the answer ends: one known turn
        // gone and one new name (or the open chat's, among several) is the same turn.
        let fresh = all.subtracting(names)
        let lost = working.keys.filter { !all.contains($0) }
        if lost.count == 1, let name = fresh.count == 1 ? fresh.first : fresh.intersection(look.open).first,
           !look.local.contains(name), let turn = working.removeValue(forKey: lost[0]) {
            working[name] = Turn(since: turn.since, sawStart: turn.sawStart)
            events.append(.started(name, since: turn.since))
        }
        if !all.isEmpty { names = all }
        let new = running.subtracting(working.keys)
        for name in new {
            working[name] = Turn(since: now, sawStart: !first)
            events.append(.started(name, since: now))
        }
        for (name, turn) in working {
            if running.contains(name) {
                working[name]?.idle = nil
                working[name]?.missed = 0
            } else if look.idle.contains(name) {
                let since = turn.idle ?? now
                working[name]?.idle = since
                if now.timeIntervalSince(since) >= 5 {
                    working[name] = nil
                    events.append(.finished(name, turn, at: since))
                }
            } else {
                // Out of sight (the window closed): let go quietly rather than guessed about.
                working[name]?.missed += 1
                if turn.missed >= 4 { working[name] = nil }
            }
        }
        first = false
        return events
    }
}
