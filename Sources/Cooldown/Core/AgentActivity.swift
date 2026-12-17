import AppKit
import Foundation

/// One place that knows which agent sessions are working right now, which wait for the person,
/// and which just finished. Every source reports here — Codex's session files, Cooldown's hooks
/// in Codex and Claude Code, and Claude Desktop's window — so a finished turn is announced once,
/// however many sources noticed it, and the menu bar can show what is busy.
@MainActor
final class AgentActivity: ObservableObject {
    static let shared = AgentActivity()

    enum Source: String { case files, hook, window, web }
    enum State: Equatable { case working, waiting }

    struct Session: Identifiable, Equatable {
        let provider: ProviderID
        let key: String
        var title: String
        var state: State
        var started: Date
        var updated: Date
        var source: Source
        var reason: String? = nil
        /// The 5-hour window's share used when the turn began, to tell what the turn cost.
        var startUsed: Double? = nil
        var startReset: Date? = nil
        var silenceSaid = false
        var id: String { "\(provider.rawValue):\(key)" }
    }

    /// What a card offers to open for this session.
    enum Opener: Equatable {
        case codexThread(String)
        case claudeChat(ClaudeChat)
        case claudeApp
        /// A Code tab session in Claude Desktop, by its Desktop id ("local_…").
        case claudeCode(String)
        case none
    }

    @Published private(set) var sessions: [String: Session] = [:]

    /// Finished turns already announced, by session, so a second source stays quiet.
    private var announced: [String: (at: Date, source: Source)] = [:]
    private var sweep: Timer?

    init() {
        sweep = Timer.every(60) { _ in
            Task { @MainActor in AgentActivity.shared.dropStale() }
        }
        // A sleeping Mac hears nothing from its agents: the silence is the Mac's, not theirs.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AgentActivity.shared.woke() }
        }
    }

    private func woke() {
        let now = Date()
        for id in sessions.keys { pulse[id] = now }
    }

    func isActive(_ provider: ProviderID, key: String) -> Bool { sessions["\(provider.rawValue):\(key)"] != nil }

    func working(_ provider: ProviderID) -> [Session] {
        sessions.values.filter { $0.provider == provider && $0.state == .working }.sorted { $0.started < $1.started }
    }

    func waiting(_ provider: ProviderID) -> [Session] {
        sessions.values.filter { $0.provider == provider && $0.state == .waiting }
    }

    // MARK: Reports

    /// A short trail of what the sources reported and what was decided (activity.log, kept small).
    nonisolated static func trace(_ text: String) {
        traceLock.lock()
        defer { traceLock.unlock() }
        // Kept: the last two megabytes, in two files.
        LogFile.append("\(traceTime.string(from: Date())) \(text)\n", to: "activity", limit: 1 << 20)
    }

    nonisolated private static let traceLock = NSLock()
    nonisolated(unsafe) private static let traceTime: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()


    /// What was busy when Cooldown last ran, and since when (from activity-now.json, if it was
    /// written in the last five minutes): after a restart a running agent keeps its real start.
    /// Only for the turn going on at launch: forgotten when that turn ends and after the first sweep,
    /// so a much later turn of the same chat does not inherit an old start.
    struct Carried {
        private(set) var starts: [String: Date] = [:]

        static func load(_ url: URL, now: Date = Date()) -> Carried {
            guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(modified) < 300,
                  let data = try? Data(contentsOf: url),
                  let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: String]] else { return Carried() }
            let format = ISO8601DateFormatter()
            var result = Carried()
            for row in rows {
                guard let agent = row["agent"], let key = row["key"], let since = row["since"].flatMap(format.date(from:)) else { continue }
                result.starts["\(agent):\(key)"] = since
            }
            return result
        }

        /// The start of a turn seen at `date`: the carried one if it is earlier.
        mutating func take(_ id: String, at date: Date) -> Date { min(date, starts.removeValue(forKey: id) ?? date) }
        mutating func forget(_ id: String) { starts[id] = nil }
        mutating func expire() { starts = [:] }
    }

    private var carried = Carried.load(Settings.appSupport.appendingPathComponent("activity-now.json"))

    func started(_ provider: ProviderID, key: String, title: String, source: Source, at date: Date = Date()) {
        if sessions["\(provider.rawValue):\(key)"] == nil { Self.trace("start \(provider.rawValue) \(source.rawValue) \(key) «\(title)»") }
        let id = "\(provider.rawValue):\(key)"
        if provider == .claude { ClaudeChatList.shared.chatStarted(key) }
        // A new turn in the same chat: you have seen the last answer and written again, so its
        // "finished" card is old news — off the Mac and the phone.
        if sessions[id] == nil, ToastController.shared.isShowing("finished-\(id)") || PhoneLink.shared.hasCard("finished-\(id)") {
            Self.trace("  new turn: «finished» card for \(id) withdrawn")
            ToastController.shared.dismiss(key: "finished-\(id)")
        }
        if var existing = sessions[id] {
            existing.state = .working
            existing.updated = date
            existing.reason = nil
            if !title.isEmpty { existing.title = title }
            sessions[id] = existing
        } else {
            let window = AppModel.shared.store(provider).snapshot?.session
            // Busy already before Cooldown restarted: the stretch goes on from when it began.
            let begin = carried.take(id, at: date)
            sessions[id] = Session(provider: provider, key: key, title: title, state: .working, started: begin, updated: date, source: source,
                                   startUsed: window?.usedPercent, startReset: window?.resetsAt)
        }
        changed()
    }

    /// Still busy (a tool ran, a token count came in): keeps the session from looking stale.
    func touch(_ provider: ProviderID, key: String) {
        let id = "\(provider.rawValue):\(key)"
        guard let session = sessions[id] else { return }
        let now = Date()
        // Work goes on after a permission question: the person has answered it.
        if session.state == .waiting, now.timeIntervalSince(session.updated) > 5 {
            sessions[id]?.state = .working
            sessions[id]?.reason = nil
            sessions[id]?.updated = now
            ToastController.shared.dismiss(key: "wait-\(id)")
            changed()
            return
        }
        // Signs of life are kept aside: they come every few seconds and change nothing on screen,
        // so they must not make the views that show `sessions` redraw.
        pulse[id] = now
    }

    private var pulse: [String: Date] = [:]

    private func lastSign(_ id: String, _ session: Session) -> Date { max(session.updated, pulse[id] ?? .distantPast) }

    /// Claude Code transcripts by session id: hooks say when a turn starts and ends, not that it is
    /// still going, so a growing transcript is the sign of life (a long turn, a question answered).
    private var transcripts: [String: String] = [:]

    func noteTranscript(_ provider: ProviderID, key: String, path: String?) {
        guard let path, !path.isEmpty else { return }
        transcripts["\(provider.rawValue):\(key)"] = path
    }

    /// Codex asks for permission for every command that needs it — also when "approve for me"
    /// is on and its own reviewer answers in seconds. So the card waits: if within 20 seconds
    /// the reviewer worked or the turn moved on, nobody needed to be asked.
    func permissionAsked(_ provider: ProviderID, key: String, title: String, reason: String, opener: Opener, at date: Date) {
        let id = "\(provider.rawValue):\(key)"
        // Signs of life are compared with when the question reached Cooldown: the hook's time is in
        // whole seconds, and a token count a moment after it would look like moving on.
        let asked = Date()
        let delay = Self.permissionDelay(provider, openRequests: CodexRequestWatcher.shared.openCount(key))
        Self.trace("permission \(id) — checking in \(Int(delay)) s")
        // A question proves the turn is on, even if its start was missed (Cooldown started during it):
        // without a session the conversation would not be followed and its question never shown.
        if sessions[id] == nil { started(provider, key: key, title: title, source: .hook, at: date) }
        check(after: delay, reviewerMayDecide: delay > 0)
        // Codex's reviewer ("approve for me") looks first; when it hands the question to the person
        // nothing moves on, so a second look later still asks.
        func check(after delay: TimeInterval, reviewerMayDecide: Bool) {
          DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            let activity = AgentActivity.shared
            if let moved = activity.pulse[id], moved > asked { Self.trace("  \(id): moved on"); return }
            if let session = activity.sessions[id], session.updated > asked { Self.trace("  \(id): changed"); return }
            if activity.sessions[id] == nil { Self.trace("  \(id): turn over"); return }
            // Codex says what it waits for: nothing open there, nobody is being asked.
            if provider == .codex, CodexRequestWatcher.shared.openCount(key) == 0 {
                Self.trace("  \(id): nothing open in Codex"); return
            }
            if reviewerMayDecide, provider == .codex, !CodexLink.isBroken, CodexThreadIndex.reviewerActive(since: date.addingTimeInterval(-2)) {
                Self.trace("  \(id): Codex's reviewer looks first; again in 40 s")
                check(after: 40, reviewerMayDecide: false)
                return
            }
            // Codex's requests arrive as cards with the answers on them (CodexRequestWatcher).
            activity.waiting(provider, key: key, title: title, reason: reason, opener: opener,
                             announce: !(provider == .codex && RequestCenter.shared.hasPending(prefix: CodexRequestWatcher.prefix(key))))
          }
        }
    }

    static func permissionDelay(_ provider: ProviderID, openRequests: Int?) -> TimeInterval {
        // Two seconds: the same request may be coming as a card with its answers (ClaudeAsks).
        provider == .codex && openRequests == nil ? 2 : 20
    }

    /// The agent stopped to ask the person (permission, a question).
    func waiting(_ provider: ProviderID, key: String, title: String, reason: String, opener: Opener, announce: Bool = true) {
        let id = "\(provider.rawValue):\(key)"
        let now = Date()
        var session = sessions[id] ?? Session(provider: provider, key: key, title: title, state: .waiting, started: now, updated: now, source: .hook)
        let wasWaiting = session.state == .waiting && sessions[id] != nil
        session.state = .waiting
        session.updated = now
        session.reason = reason
        if !title.isEmpty { session.title = title }
        sessions[id] = session
        changed()
        guard !wasWaiting, announce, Settings.notifyAttention, !AppModel.shared.demoActive else { return }
        let name = session.title.isEmpty ? provider.displayName : session.title
        Notifier.shared.post(id: "wait-\(id)-\(Int(now.timeIntervalSince1970))",
                             title: L("%@ ждёт вас: «%@»", "\(provider.displayName)", "\(name)"), body: reason,
                             toast: ToastContent(key: "wait-\(id)", kind: .attention, provider: provider,
                                                 title: L("%@ ждёт вашего решения", "\(provider.displayName)"),
                                                 body: "«\(name)»: \(reason)", actions: [Self.action(opener, provider)],
                                                 life: .auto(20), threadId: Self.thread(opener)))
    }

    /// A turn ended. `duration` is known to sources that saw it start; otherwise the session's
    /// own start (if any source reported it) is used.
    /// `startUnknown`: the source only saw the turn midway (Cooldown started during it), so its
    /// own start time says nothing about how long the turn ran.
    func finished(_ provider: ProviderID, key: String, title: String, message: String, duration: TimeInterval?,
                  source: Source, opener: Opener, at date: Date = Date(), startUnknown: Bool = false, tokens: Int? = nil,
                  project: String? = nil, model: String? = nil) {
        let id = "\(provider.rawValue):\(key)"
        let session = sessions.removeValue(forKey: id)
        carried.forget(id)
        ToastController.shared.dismiss(key: "wait-\(id)")
        changed()
        if provider == .claude {
            // The answer has used some of the limit: read it again shortly (the server counts it in a moment).
            // Not forced: /usage keeps its own pace (shortened after a turn) and its back-off.
            Task { await ClaudeUsageCLI.shared.noteTurnFinished() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { Task { await AppModel.shared.claude.refreshLimits() } }
        }
        let length = startUnknown ? nil : (duration ?? session.map { date.timeIntervalSince($0.started) })
        Self.trace("finish \(provider.rawValue) \(source.rawValue) \(key) length=\(length.map { String(Int($0)) } ?? "?")")
        // The same turn told by a second source (hooks and files both saw it) is said once; a new
        // turn reported by the same source is news again.
        // (A file Codex rewrote can show the very same turn again: same moment, skipped too.)
        if let last = announced[id], (last.source != source && abs(date.timeIntervalSince(last.at)) < 120)
            || abs(date.timeIntervalSince(last.at)) < 2 {
            Self.trace("  skip: already announced by \(last.source.rawValue)"); return
        }
        // Short turns are not news; a turn of unknown length is announced.
        if let length, length < Settings.finishedMinSeconds { announced[id] = (date, source); Self.trace("  skip: short"); return }
        announced[id] = (date, source)
        let name = !title.isEmpty ? title : (session?.title.isEmpty == false ? session!.title : L("%@: задача", "\(provider.displayName)"))
        if name == "Guardian review" { return }
        let text = message.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        // A turn cut short by the limit is not "finished": say that the limit stopped it. A whole
        // answer that came in just as the limit ran out did finish: it is told as finished (the
        // limit gets its own card), so nothing is set to be "continued" that needs no continuing.
        if Self.looksLikeLimit(text) || (Self.spent(provider) != nil && text.isEmpty) {
            Self.trace("  stopped by the limit")
            stoppedByLimit(provider, name: name, opener: opener)
            return
        }
        if let used = AppModel.shared.store(provider).snapshot?.session, !used.isExpired(at: date), used.usedPercent >= 90 {
            // Close to the limit: the numbers may not show it was hit yet. Look again shortly.
            Self.trace("  near the limit, checking again")
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(6))
                // Claude's usage server asked to wait: forcing it now would only prolong that.
                let rateLimited = provider == .claude ? await ClaudeUsageCLI.shared.rateLimited : false
                await AppModel.shared.store(provider).refreshLimits(force: !rateLimited)
                if Self.spent(provider) != nil {
                    Self.trace("  stopped by the limit (after re-check)")
                    self.stoppedByLimit(provider, name: name, opener: opener)
                } else {
                    self.announceFinished(provider, id: id, name: name, text: text, length: length, session: session, date: date,
                                          opener: opener, tokens: tokens, project: project, model: model)
                }
            }
            return
        }
        announceFinished(provider, id: id, name: name, text: text, length: length, session: session, date: date,
                         opener: opener, tokens: tokens, project: project, model: model)
    }

    /// When the 5-hour window of `provider` is spent right now: its reset time, otherwise nil.
    /// Windows in which a turn really was stopped by the limit, by reset time.
    private static var limitHit: [ProviderID: Date] = [:]

    /// Codex reports whole percents, so "100" can still leave room for a request: for Codex only
    /// its own "limit reached" or a turn actually stopped by the limit counts. Claude's reading
    /// says "limit reached" itself.
    nonisolated static func isSpent(_ provider: ProviderID, remaining: Double, limitReached: Bool, stopped: Bool) -> Bool {
        if limitReached || stopped { return true }
        return provider == .claude && remaining < 0.5
    }

    /// A turn stopped by the limit while the week reads 99 % and the five hours are far from it:
    /// the week ran out (it is rounded down), so its reset, not the five-hour one, is when work goes on.
    nonisolated static func weekStopped(session: Double?, weekly: Double?) -> Bool {
        (weekly ?? 0) >= 99 && (session ?? 0) < 99
    }

    /// The limit came back before its time (reset by hand or by the service): a reading taken
    /// well after the stop shows neither window near the end. A reading from before the stop
    /// (or just around it) proves nothing.
    nonisolated static func openedEarly(session: Double?, weekly: Double?, limitReached: Bool,
                                        fetchedAt: Date, since: Date?) -> Bool {
        guard let since, fetchedAt > since.addingTimeInterval(30), !limitReached, let session, session < 90 else { return false }
        return (weekly ?? 0) < 99
    }

    static func spent(_ provider: ProviderID, now: Date = Date()) -> Date? {
        // The week spent: work waits for the weekly reset, whatever the five-hour window says.
        // Or 99 % (rounded down) when a turn really was stopped by this week's limit.
        if let s = AppModel.shared.store(provider).snapshot, let week = s.weekly, !week.isExpired(at: now),
           week.usedPercent >= 100 && (provider != .codex || s.limitReached)
            || week.usedPercent >= 99 && limitHit[provider].map({ abs($0.timeIntervalSince(week.resetsAt)) < 30 * 60 }) == true {
            if provider == .codex { AutoResume.codexSpentUntil = week.resetsAt }
            return week.resetsAt
        }
        guard let s = AppModel.shared.store(provider).snapshot, let w = s.session, !w.isExpired(at: now) else {
            if provider == .codex { AutoResume.codexSpentUntil = nil }
            return nil
        }
        let until = isSpent(provider, remaining: w.remainingPercent, limitReached: s.limitReached,
                            stopped: limitHit[provider].map { abs($0.timeIntervalSince(w.resetsAt)) < 30 * 60 } ?? false) ? w.resetsAt : nil
        if provider == .codex { AutoResume.codexSpentUntil = until }
        return until
    }

    /// The limit reads 100 %, but the agent may still be finishing its turn on what is left over
    /// (Claude and Codex do not stop at the exact moment). Since when that has been so, per agent.
    private static var spentWhileWorking: [ProviderID: Date] = [:]

    /// Spent and done: the limit is out and the agent is no longer at work (or has been "at work"
    /// for more than ten minutes past it, which means the session was not seen to end). Only then
    /// are "limit spent", the countdown in the menu bar and on the phone shown; while the turn goes
    /// on, the agent's work light stays instead.
    static func spentAndStopped(_ provider: ProviderID, now: Date = Date()) -> Date? {
        guard let reset = spent(provider, now: now) else { spentWhileWorking[provider] = nil; return nil }
        guard !shared.working(provider).isEmpty else { spentWhileWorking[provider] = nil; return reset }
        let since = spentWhileWorking[provider] ?? now
        if spentWhileWorking[provider] == nil {
            spentWhileWorking[provider] = now
            trace("\(provider.rawValue): limit at 100 % while still working — waiting for the turn to end")
        }
        return now.timeIntervalSince(since) > 10 * 60 ? reset : nil
    }

    /// The agent's last words are its limit notice ("You've hit your usage limit…").
    nonisolated static func looksLikeLimit(_ text: String) -> Bool {
        guard !text.isEmpty, text.count < 400 else { return false }
        let pattern = #"(?i)(usage limit|hit your (usage )?limit|reached your (usage )?limit|limit reached|limit will reset|out of (extra )?usage|rate.?limit|достигли лимита|лимит (исчерпан|использования)|исчерпали лимит)"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    /// Sessions the same limit stopped, per agent: one card names them all.
    private var stoppedNames: [ProviderID: (reset: Date?, names: [String])] = [:]

    /// Names stopped by the window ending at `reset`, newest last; a new window starts the list over.
    nonisolated static func collect(_ list: (reset: Date?, names: [String])?, name: String, reset: Date?) -> (reset: Date?, names: [String]) {
        let same: Bool
        switch (list?.reset, reset) {
        case (nil, nil): same = list != nil
        case let (a?, b?): same = abs(a.timeIntervalSince(b)) < 30 * 60
        default: same = false
        }
        let names = (same ? list?.names ?? [] : []).filter { $0 != name } + [name]
        return (reset ?? list?.reset, names)
    }

    /// The sessions stopped before the newest one, as a sentence for its card (nil: none).
    nonisolated static func alsoStopped(_ others: [String]) -> String? {
        guard !others.isEmpty else { return nil }
        // Quoted the way the person's language quotes.
        let open = AppLanguage.locale.quotationBeginDelimiter ?? "«", close = AppLanguage.locale.quotationEndDelimiter ?? "»"
        let shown = others.suffix(3).reversed().map { open + $0 + close }.joined(separator: ", ")
        let more = others.count - 3
        return L("Также остановлены: %@.", more > 0 ? shown + " " + L("и ещё %@", "\(more)") : shown)
    }

    /// The turn stopped because the limit ran out: one card that says so, in place of the plain
    /// "limit spent" card, with when work can go on.
    private func stoppedByLimit(_ provider: ProviderID, name: String, opener: Opener) {
        guard !AppModel.shared.demoActive else { return }
        let snapshot = AppModel.shared.store(provider).snapshot
        let week = snapshot?.weekly.flatMap { $0.isExpired(at: Date()) ? nil : $0 }
        let weekOut = week.map { Self.weekStopped(session: snapshot?.session?.usedPercent, weekly: $0.usedPercent) } ?? false
        let reset = Self.spent(provider) ?? (weekOut ? week?.resetsAt : nil) ?? snapshot?.session?.resetsAt
        if let reset { Self.limitHit[provider] = reset }
        if let reset {
            // checkThresholds must not post its own "limit spent" card for this window as well.
            Settings.notifiedKeys += ["out-\(provider.rawValue)-\(Int(reset.timeIntervalSince1970))"]
            Settings.setPendingReset(provider, reset)
        }
        // Only a stop in Claude Desktop names a chat to continue; Claude Code in a terminal does not.
        if provider == .claude, ClaudeSender.pendingChat == nil {
            switch opener {
            case .claudeChat(let chat): ClaudeSender.rememberChatForReset(chat)
            case .claudeApp: ClaudeSender.rememberChatForReset()
            // A Code tab session is not a chat "Продолжить" can type into; no other chat stands in for it.
            case .claudeCode, .codexThread, .none: break
            }
        }
        let list = Self.collect(stoppedNames[provider], name: name, reset: reset)
        stoppedNames[provider] = list
        var content = ToastCatalog.limitStopped(provider, name: name, reset: reset, opener: opener)
        EventLog.shared.add(CooldownEvent(kind: .budget, provider: provider, title: content.title, body: content.body,
                                          threadId: Self.thread(opener)))
        // The card takes the place of "limit spent": off with it. Quiet hours are Notifier's to keep.
        guard Settings.notifyThresholds else { return }
        if let also = Self.alsoStopped(Array(list.names.dropLast())) { content.body += " " + also }
        Notifier.shared.post(id: "stopped-\(provider.rawValue)-\(Int(Date().timeIntervalSince1970))",
                             title: content.title, body: content.body, toast: content, record: false)
    }

    private func announceFinished(_ provider: ProviderID, id: String, name: String, text: String, length: TimeInterval?,
                                  session: Session?, date: Date, opener: Opener, tokens: Int?, project: String?, model: String?) {
        let demo = AppModel.shared.demoActive
        let minutes = length.map { Int(($0 / 60).rounded()) }
        // What the turn cost: its length, tokens and the share of the 5-hour limit it took
        // (not in the demo: its limits are made up).
        var limitShare: Double?
        if !demo, let session, let used = session.startUsed, let reset = session.startReset,
           let now = AppModel.shared.store(provider).snapshot?.session, abs(now.resetsAt.timeIntervalSince(reset)) < 600 {
            limitShare = max(0, now.usedPercent - used)
        }
        var cost: [String] = []
        if let minutes, minutes > 0 { cost.append(L("%@ мин", "\(minutes)")) }
        if let tokens, tokens > 0 { cost.append(L("%@ токенов", "\(Format.tokens(tokens))")) }
        if let limitShare, limitShare >= 1 { cost.append(L("≈%@ лимита", "\(Format.percent(limitShare))")) }
        let summary = cost.joined(separator: " · ")
        var detail = text.isEmpty ? (minutes.map { L("Работал %@ мин.", "\($0)") } ?? L("Готово.")) : String(text.prefix(200))
        if !summary.isEmpty && !text.isEmpty { detail += "\n" + summary }
        // Codex's own index knows each conversation's folder, model and reasoning level.
        var project = project, model = model
        if provider == .codex, let thread = Self.thread(opener), let info = CodexThreadIndex.thread(id: thread) {
            if project == nil, !info.cwd.isEmpty { project = info.cwd }
            if model == nil, !info.model.isEmpty { model = info.effort.isEmpty ? info.model : "\(info.model) · \(info.effort)" }
        }
        // The turn is counted whatever the cards: the stats are not a notification.
        TurnLog.shared.add(TurnLog.Turn(provider: provider, title: name, ended: date, seconds: length, tokens: tokens,
                                        limitShare: limitShare, thread: Self.thread(opener), project: project, model: model))
        DailyLog.shared.countFinished(provider, at: date)
        guard Settings.notifyFinished, !demo else { Self.trace("  skip: off/demo"); return }
        Self.trace("  announce")
        EventLog.shared.add(CooldownEvent(kind: .finished, provider: provider, title: L("%@ закончил «%@»", "\(provider.displayName)", "\(name)"),
                                          body: detail, threadId: Self.thread(opener)))
        // A new turn in this chat began already (the card is a few seconds behind the answer):
        // the person is there and has seen it.
        if sessions[id] != nil { Self.trace("  no card: a new turn already began in \(id)"); return }
        Notifier.shared.post(id: "finished-\(id)-\(Int(date.timeIntervalSince1970))",
                             title: L("%@ закончил «%@»", "\(provider.displayName)", "\(name)"), body: detail,
                             toast: ToastContent(key: "finished-\(id)", kind: .finished, provider: provider,
                                                 title: L("%@ закончил «%@»", "\(provider.displayName)", "\(name)"), body: detail,
                                                 actions: [Self.action(opener, provider)], life: .auto(12),
                                                 threadId: Self.thread(opener)),
                             record: false)
    }

    /// A turn that ended with an error (Claude Code says so through its hook).
    func failed(_ provider: ProviderID, key: String, title: String, reason: String, opener: Opener) {
        let id = "\(provider.rawValue):\(key)"
        let session = sessions.removeValue(forKey: id)
        carried.forget(id)
        ToastController.shared.dismiss(key: "wait-\(id)")
        changed()
        Self.trace("failed \(provider.rawValue) \(key) \(reason)")
        let name = !title.isEmpty ? title : (session?.title ?? provider.displayName)
        if Self.looksLikeLimit(reason) || Self.spent(provider) != nil {
            stoppedByLimit(provider, name: name, opener: opener)
            return
        }
        guard Settings.notifyFinished, !AppModel.shared.demoActive else { return }
        let body = reason.isEmpty ? L("Работа прервалась с ошибкой — откройте сессию и посмотрите.") : String(reason.prefix(200))
        EventLog.shared.add(CooldownEvent(kind: .failure, provider: provider, title: L("%@ остановился с ошибкой: «%@»", "\(provider.displayName)", "\(name)"), body: body))
        Notifier.shared.post(id: "failed-\(id)-\(Int(Date().timeIntervalSince1970))",
                             title: L("%@ остановился с ошибкой", "\(provider.displayName)"), body: "«\(name)»: \(body)",
                             toast: ToastContent(key: "failed-\(id)", kind: .warning, provider: provider,
                                                 title: L("%@ остановился с ошибкой", "\(provider.displayName)"), body: "«\(name)»: \(body)",
                                                 actions: [Self.action(opener, provider)], life: .auto(20)),
                             record: false)
    }

    /// Interrupted, closed or gone: no card, just no longer busy.
    func ended(_ provider: ProviderID, key: String) {
        carried.forget("\(provider.rawValue):\(key)")
        ToastController.shared.dismiss(key: "wait-\(provider.rawValue):\(key)")
        if sessions["\(provider.rawValue):\(key)"] != nil { Self.trace("end \(provider.rawValue) \(key)") }
        if sessions.removeValue(forKey: "\(provider.rawValue):\(key)") != nil { changed() }
    }

    /// Sessions a source can see directly (Claude's window) are replaced as a whole on each look.
    func replace(_ provider: ProviderID, source: Source, with keys: Set<String>) {
        for session in sessions.values where session.provider == provider && session.source == source && !keys.contains(session.key) {
            Self.trace("gone \(provider.rawValue) \(session.key)")
        }
        let kept = sessions.filter { $0.value.provider != provider || $0.value.source != source || keys.contains($0.value.key) }
        // Assigned only when something went: every assignment redraws the views that show `sessions`.
        guard kept.count != sessions.count else { return }
        sessions = kept
        changed()
    }

    private var lastSweep = Date()

    private func dropStale() {
        let now = Date()
        // The sweep runs every minute; a longer gap means the Mac slept (the timer can fire before
        // the wake notice arrives).
        if now.timeIntervalSince(lastSweep) > 180 { woke() }
        lastSweep = now
        for (id, session) in sessions {
            guard let path = transcripts[id],
                  let written = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  written > lastSign(id, session) else { continue }
            touch(session.provider, key: session.key)
        }
        transcripts = transcripts.filter { sessions[$0.key] != nil }
        let before = sessions
        // Hooks and files tell when a turn ends; if that word never came (crash, closed app),
        // forget the session after a long silence instead of showing it busy forever.
        // Codex reports progress all the time; a long silence while it is said to be working is
        // worth a look (stuck, or waiting for something it did not say).
        for (id, session) in sessions where session.provider == .codex && session.state == .working && !session.silenceSaid
            && now.timeIntervalSince(lastSign(id, session)) > 15 * 60 && Settings.notifyAttention && !AppModel.shared.demoActive {
            sessions[id]?.silenceSaid = true
            let name = session.title.isEmpty ? L("задача") : session.title
            Notifier.shared.post(id: "silence-\(id)-\(Int(now.timeIntervalSince1970))", title: L("Codex молчит 15 минут: «%@»", "\(name)"),
                                 body: L("Работа не закончена, но новых шагов нет. Возможно, стоит заглянуть."),
                                 toast: ToastContent(key: "silence-\(id)", kind: .attention, provider: .codex,
                                                     title: L("Codex молчит 15 минут"),
                                                     body: L("«%@»: работа не закончена, но новых шагов нет. Возможно, стоит заглянуть.", "\(name)"),
                                                     actions: [.openCodexThread(session.key)], life: .auto(20), threadId: session.key))
        }
        sessions = sessions.filter { now.timeIntervalSince(lastSign($0.key, $0.value)) < ($0.value.provider == .codex ? 45 : 20) * 60 }
        pulse = pulse.filter { sessions[$0.key] != nil }
        // A question nobody reports as answered: after ten minutes it is shown as work again.
        for (id, session) in sessions where session.state == .waiting && now.timeIntervalSince(session.updated) > 600 {
            sessions[id]?.state = .working
            sessions[id]?.reason = nil
        }
        announced = announced.filter { now.timeIntervalSince($0.value.at) < 600 }
        // A minute after launch, turns that were busy before the restart have been seen again.
        carried.expire()
        if sessions != before { changed() }
    }

    /// When each agent was last seen at work (any session working), for pacing limit readings.
    private(set) var lastBusy: [ProviderID: Date] = [:]

    /// How long ago `provider` last worked; 0 while it works, nil if not since Cooldown started.
    func idleFor(_ provider: ProviderID) -> TimeInterval? {
        if !working(provider).isEmpty { return 0 }
        return lastBusy[provider].map { Date().timeIntervalSince($0) }
    }

    private func changed() {
        for provider in ProviderID.agents where !working(provider).isEmpty {
            lastBusy[provider] = Date()
            AgentSetup.shared.noticeInUse(provider)
        }
        AppModel.shared.activityChanged()
        // Codex conversations at work are followed for their requests (permissions, questions).
        CodexRequestWatcher.shared.follow(Set(sessions.values.filter { $0.provider == .codex && UUID(uuidString: $0.key) != nil }
            .map { $0.key.lowercased() }))
        // A plain record of what is busy now, for checking Cooldown from outside.
        let rows = sessions.values.map { ["agent": $0.provider.rawValue, "key": $0.key, "title": $0.title,
                                          "state": $0.state == .working ? "working" : "waiting", "source": $0.source.rawValue,
                                          "since": ISO8601DateFormatter().string(from: $0.started)] }
        if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted]) {
            try? data.write(to: Settings.appSupport.appendingPathComponent("activity-now.json"), options: .atomic)
        }
    }

    private static func action(_ opener: Opener, _ provider: ProviderID) -> ToastAction {
        switch opener {
        case .codexThread(let id): return .openCodexThread(id)
        case .claudeChat(let chat): return .openClaudeChat(chat)
        case .claudeApp: return .openClaude
        case .claudeCode(let session): return .openClaudeCode(session)
        case .none: return .app(provider)
        }
    }

    /// A chat of `provider` at work right now that isn't set to continue after a reset yet.
    func unwatchedWorking(_ provider: ProviderID) -> (Opener, String)? {
        for session in working(provider).sorted(by: { $0.updated > $1.updated }) {
            let opener: Opener
            if provider == .codex {
                opener = .codexThread(session.key)
            } else if session.key.hasPrefix("chat:") {
                opener = .claudeChat(ClaudeChat(id: String(session.key.dropFirst("chat:".count)), title: session.title))
            } else {
                continue
            }
            if Self.canContinueAfterReset(opener) { return (opener, session.title) }
        }
        return nil
    }

    /// A chat that can be put on "continue after the reset": a Codex task not watched yet, or a Claude
    /// chat not in the list yet.
    static func canContinueAfterReset(_ opener: Opener) -> Bool {
        switch opener {
        case .codexThread(let id): return !AutoResume.shared.isWatched(id)
        case .claudeChat(let chat): return !ClaudeChatList.shared.entries.contains { $0.chat.matches(chat) }
        default: return false
        }
    }

    /// Puts the chat on "continue after the reset". Returns a sentence for the person.
    @discardableResult
    static func continueAfterReset(_ opener: Opener) async -> String {
        switch opener {
        case .codexThread(let id):
            do {
                try await AppModel.shared.startTask(id, maxResumes: 2)
                return L("Cooldown продолжит задачу сам после сброса.")
            } catch {
                return ResumeError.friendly(error)
            }
        case .claudeChat(let chat):
            ClaudeChatList.shared.add(chat)
            return ClaudeAutoContinue.afterResetSentence
        default:
            return ""
        }
    }

    private static func thread(_ opener: Opener) -> String? {
        if case .codexThread(let id) = opener { return id }
        return nil
    }
}
