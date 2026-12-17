import CryptoKit
import Foundation

/// The decisions of auto-continue as pure functions of what Codex reports, so they can be
/// tested without the app. Everything here errs on the side of not sending.
enum ResumeRules {
    enum Action: Equatable { case send, wait, stop }

    struct Verdict: Equatable {
        let action: Action
        /// One of the task states of `ResumeStatus`.
        let taskState: String
        let reason: String
        /// The failed turn a continuation would answer (only for `send`).
        var failedTurn: String? = nil
        var model: String? = nil
    }

    // MARK: Turns

    enum Latest {
        case none
        case turn([String: Any])
        /// History is partial, in an unknown form, or the newest turn cannot be told apart.
        case unclear
    }

    /// The turns the state holds, oldest first, and which one is the newest.
    static func turns(_ state: [String: Any]) -> (all: [[String: Any]], latest: Latest) {
        if let raw = state["turnHistory"], !JSON.isNull(raw) {
            guard let history = raw as? [String: Any], history["kind"] as? String == "canonical",
                  let body = history["history"] as? [String: Any], let islands = body["islands"] as? [Any],
                  let entities = body["entitiesByKey"] as? [String: Any] else { return ([], .unclear) }
            var all: [[String: Any]] = []
            for island in islands {
                for entry in (island as? [String: Any])?["entries"] as? [Any] ?? [] {
                    if let key = (entry as? [String: Any])?["value"] as? String, let turn = entities[key] as? [String: Any] {
                        all.append(turn)
                    }
                }
            }
            // Only the newest island can hold the newest turn, and only if nothing newer exists.
            guard let newest = islands.last as? [String: Any] else { return (all, islands.isEmpty ? .none : .unclear) }
            guard ((newest["newerBoundary"] as? [String: Any])?["status"] as? String) == "exhausted",
                  let entries = newest["entries"] as? [Any] else { return (all, .unclear) }
            guard let last = entries.last else { return (all, islands.count == 1 ? .none : .unclear) }
            guard let key = (last as? [String: Any])?["value"] as? String, let turn = entities[key] as? [String: Any] else {
                return (all, .unclear)
            }
            return (all, .turn(turn))
        }
        if let list = state["turns"] as? [Any] {
            let all = list.compactMap { $0 as? [String: Any] }
            guard let last = list.last else { return ([], .none) }
            guard let turn = last as? [String: Any] else { return (all, .unclear) }
            return (all, .turn(turn))
        }
        return ([], .unclear)
    }

    static func turnId(_ turn: [String: Any]) -> String? { JSON.nonEmptyString(turn["turnId"]) ?? JSON.nonEmptyString(turn["id"]) }

    /// Only Codex's own error code says the usage limit stopped a turn; the text never does.
    static func failedOnUsageLimit(_ turn: [String: Any]) -> Bool {
        guard turn["status"] as? String == "failed", let error = turn["error"] as? [String: Any] else { return false }
        let codes: Set<String> = ["usageLimitExceeded", "UsageLimitExceeded"]
        switch error["codexErrorInfo"] {
        case let code as String: return codes.contains(code)
        case let tagged as [String: Any]: return tagged.keys.count == 1 && codes.contains(tagged.keys.first ?? "")
        default: return false
        }
    }

    // MARK: Requests

    /// The app's folder picker left behind by an older, interrupted turn of the same conversation
    /// is not waiting for anyone. It is only ignored, never answered or removed.
    private static let leftoverTool: [String?] = ["codex_app", "setup_codex_context_picker"]

    static func isLeftover(_ request: [String: Any], thread: String, turns: [[String: Any]], latest: String?) -> Bool {
        guard request["method"] as? String == "item/tool/call", let params = request["params"] as? [String: Any],
              [params["namespace"] as? String, params["tool"] as? String] == leftoverTool,
              (params["threadId"] as? String)?.lowercased() == thread.lowercased(),
              let turn = JSON.nonEmptyString(params["turnId"]), let latest, turn != latest else { return false }
        return turns.contains { turnId($0) == turn && $0["status"] as? String == "interrupted" }
    }

    // MARK: Deciding from the live state

    /// Send, wait or stop, from one live snapshot of the conversation.
    static func decide(_ state: [String: Any], thread: String) -> Verdict {
        let model = JSON.nonEmptyString(state["latestModel"])
        func verdict(_ action: Action, _ taskState: String, _ reason: String, failed: String? = nil) -> Verdict {
            Verdict(action: action, taskState: taskState, reason: reason, failedTurn: failed, model: model)
        }
        guard state["hostId"] as? String == "local" else {
            return verdict(.stop, "unsupported", L("Диалог идёт не на этом Mac."))
        }
        let saved = JSON.bool(state["ephemeral"]) == false
            || (state["ephemeral"] == nil && JSON.nonEmptyString(state["rolloutPath"]) != nil)
        guard saved else { return verdict(.stop, "unsupported", L("Диалог не сохраняется, такой продолжить нельзя.")) }
        if (state["resumeState"] as? String) != "resumed" {
            return verdict(.wait, "connecting", L("Codex ещё загружает диалог."))
        }
        let (all, latest) = turns(state)
        var latestTurn: [String: Any]?
        if case .turn(let turn) = latest { latestTurn = turn }
        let latestId = latestTurn.flatMap(turnId)

        // No list at all is not the same as an empty one: then nobody can say nothing is waiting.
        let listed = state["requests"] as? [Any]
        if listed == nil {
            return verdict(.stop, "unknown", L("Codex не сообщил, ждёт ли диалог ответа."))
        }
        let waiting = (listed ?? []).filter { raw in
            guard let request = raw as? [String: Any] else { return true }
            return !isLeftover(request, thread: thread, turns: all, latest: latestId)
        }
        if !waiting.isEmpty {
            return verdict(.stop, "needs_attention", L("Codex ждёт вашего ответа в диалоге."))
        }
        if says(state, "threadGoalResumeConfirmation") {
            return verdict(.stop, "needs_attention", L("Codex просит подтвердить продолжение цели."))
        }
        let goal = goalState(state["threadGoal"])
        if goal == .inactive {
            return verdict(.stop, "needs_attention", L("Цель диалога не активна — решите, что с ней делать."))
        }
        if says(state, "queuedFollowUps") {
            return verdict(.stop, "needs_attention", L("В очереди есть ваше сообщение — Codex отправит его сам."))
        }
        guard let runtime = state["threadRuntimeStatus"] as? [String: Any], let kind = runtime["type"] as? String else {
            return verdict(.stop, "unknown", L("Codex не сообщил состояние диалога."))
        }
        switch kind {
        case "active":
            if says(runtime, "activeFlags") {
                return verdict(.stop, "needs_attention", L("Codex ждёт чего-то от вас."))
            }
            return verdict(.wait, "running", L("Codex работает над задачей."))
        case "idle", "systemError":
            break
        default:
            return verdict(.wait, "connecting", L("Codex меняет состояние диалога."))
        }
        switch latest {
        case .none: return verdict(.stop, "empty", L("В диалоге ещё нет задач."))
        case .unclear: return verdict(.stop, "unknown", L("Не видно, какая задача в диалоге последняя."))
        case .turn: break
        }
        guard let turn = latestTurn, let id = latestId else {
            return verdict(.stop, "unknown", L("У последней задачи нет номера."))
        }
        let status = turn["status"] as? String ?? ""
        switch status {
        case "inProgress":
            return verdict(.wait, "running", L("Codex работает над задачей."))
        case "completed":
            if goal == .active { return verdict(.wait, "running", L("Codex продолжает работу над целью.")) }
            return verdict(.stop, "idle", L("Задача завершена."))
        case "interrupted":
            return verdict(.stop, "interrupted", L("Задачу прервали."))
        case "failed":
            if failedOnUsageLimit(turn) {
                return verdict(.send, "quota_limited", L("Задача остановилась: закончился лимит."), failed: id)
            }
            return verdict(.stop, "other_failure", L("Задача остановилась с ошибкой, не из-за лимита."))
        default:
            return verdict(.stop, "unknown", L("Незнакомое состояние последней задачи."))
        }
    }

    private enum Goal { case none, active, inactive }

    /// No goal, an active one, or one in any other condition (paused, done, of an unknown form).
    private static func goalState(_ raw: Any?) -> Goal {
        if JSON.isNull(raw) { return .none }
        return (raw as? [String: Any])?["status"] as? String == "active" ? .active : .inactive
    }

    /// Whether a field holds something (a flag set, a non-empty list).
    private static func says(_ object: [String: Any], _ key: String) -> Bool { JSON.truthy(object[key]) }

    /// The parts of the state that decide what a continuation would do. If any of them changes
    /// between deciding to send and sending, the decision no longer holds.
    static func fingerprint(_ state: [String: Any]) -> String? {
        var parts: [String: Any] = [:]
        // Not the runtime status or resume state: `decide` checks those on fresh data, and after a
        // Codex restart they change on their own, which is no reason to stop the watch.
        for key in ["cwd", "latestModel", "latestReasoningEffort", "latestCollaborationMode", "currentPermissions",
                    "latestThreadSettings", "threadGoal", "requests", "queuedFollowUps"] {
            parts[key] = state[key] ?? NSNull()
        }
        if case .turn(let turn) = turns(state).latest {
            parts["latestTurn"] = ["id": turnId(turn) ?? NSNull(), "status": turn["status"] ?? NSNull(), "error": turn["error"] ?? NSNull()]
        } else {
            parts["latestTurn"] = NSNull()
        }
        guard let data = JSON.canonical(parts) else { return nil }
        return (state["saved"] == nil ? fingerprintVersion : savedVersion) + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Stored fingerprints of another make (an earlier Cooldown) are taken again, not compared.
    static let fingerprintVersion = "v2:"
    private static let savedVersion = "v2s:"

    /// Two fingerprints that can be compared: of the live state, or both of the saved one.
    static func comparable(_ a: String, _ b: String) -> Bool { a.prefix { $0 != ":" } == b.prefix { $0 != ":" } }

    // MARK: Saved state (Codex apps without a local socket)

    /// Read from another process, a turn at work looks "interrupted" like one that was stopped,
    /// but has no end time. It is at work if the app running now started it, or its file is still
    /// being written (a terminal session); otherwise the app died in the middle of it.
    static func markRunning(_ thread: [String: Any], appSince: Date?, written: Date?, now: Date) -> [String: Any] {
        guard var turns = thread["turns"] as? [Any], var last = turns.last as? [String: Any], last["status"] as? String == "interrupted",
              last["completedAt"] is NSNull, let started = JSON.number(last["startedAt"]) else { return thread }
        // The start is in whole seconds.
        let byApp = appSince.map { started >= $0.timeIntervalSince1970 - 1 } ?? false
        guard byApp || (written.map { now.timeIntervalSince($0) < 600 } ?? false) else { return thread }
        last["status"] = "inProgress"
        turns[turns.count - 1] = last
        var thread = thread
        thread["turns"] = turns
        return thread
    }

    /// A saved conversation in the shape of the live state. A request waiting for an answer keeps
    /// its turn at work, so it needs no list of its own here.
    static func savedState(_ thread: [String: Any], queue: [[String: Any]], goal: Any?) -> [String: Any] {
        let running = ((thread["turns"] as? [Any])?.last as? [String: Any])?["status"] as? String == "inProgress"
        return ["saved": true, "hostId": "local", "ephemeral": thread["ephemeral"] ?? NSNull(), "rolloutPath": thread["path"] ?? NSNull(),
                "resumeState": "resumed", "requests": [Any](), "queuedFollowUps": queue, "threadGoal": goal ?? NSNull(),
                "threadRuntimeStatus": ["type": running ? "active" : "idle"], "turns": thread["turns"] ?? NSNull(),
                "cwd": thread["cwd"] ?? NSNull(), "latestModel": thread["model"] ?? NSNull(),
                "latestReasoningEffort": thread["reasoningEffort"] ?? NSNull()]
    }

    /// The turn that a message with this id of ours started (or joined).
    static func turn(with messageId: String, in thread: [String: Any]) -> String? {
        for case let turn as [String: Any] in (thread["turns"] as? [Any] ?? []).reversed() {
            let items = turn["items"] as? [[String: Any]] ?? []
            if items.contains(where: { $0["type"] as? String == "userMessage" && $0["clientId"] as? String == messageId }) { return turnId(turn) }
        }
        return nil
    }

    // MARK: Saved history (watching only)

    /// What the saved history (`thread/read`) says. It may allow watching, never sending.
    static func judgeHistory(_ thread: [String: Any]) -> (state: String, reason: String) {
        if JSON.bool(thread["ephemeral"]) == true { return ("unsupported", L("Диалог не сохраняется, такой продолжить нельзя.")) }
        guard let turns = thread["turns"] as? [Any] else { return ("unknown", L("Не удалось прочитать историю диалога.")) }
        guard let last = turns.last else { return ("empty", L("В диалоге ещё нет задач.")) }
        guard let turn = last as? [String: Any], turnId(turn) != nil else { return ("unknown", L("Не видно, какая задача в диалоге последняя.")) }
        let status = turn["status"] as? String ?? ""
        switch status {
        case "completed": return ("idle", L("Задача завершена."))
        case "interrupted": return ("interrupted", L("Задачу прервали."))
        case "inProgress": return ("running", L("По сохранённой истории задача ещё выполняется."))
        case "failed":
            if failedOnUsageLimit(turn) { return ("quota_limited", L("Задача остановилась: закончился лимит.")) }
            return ("other_failure", L("Задача остановилась с ошибкой, не из-за лимита."))
        default:
            return ("unknown", L("Незнакомое состояние последней задачи."))
        }
    }

    /// The id of the newest saved turn, if the history is readable.
    static func latestSavedTurn(_ thread: [String: Any]) -> String? {
        ((thread["turns"] as? [Any])?.last as? [String: Any]).flatMap(turnId)
    }

    // MARK: Limits

    enum Limits: Equatable {
        case available
        /// Still used up: look again at this moment (just after the reset).
        case notYet(Date)
        /// The numbers are not current yet: look again at this moment.
        case stale(Date)
        /// Something only the person can sort out (spend control, unknown buckets, odd data).
        case blocked(String)
    }

    /// Whether Codex's own limits say work can go on now. Only a fresh reading counts.
    static func judgeLimits(_ result: [String: Any], now: Date) -> Limits {
        var bucket: [String: Any]?
        let byId = result["rateLimitsByLimitId"] as? [String: Any] ?? [:]
        let single = result["rateLimits"] as? [String: Any]
        if let own = byId["codex"] as? [String: Any] {
            bucket = own
        } else if byId.isEmpty {
            bucket = single
        } else if byId.count == 1, let single, let only = byId.values.first as? [String: Any],
                  JSON.canonical(only) == JSON.canonical(single) {
            bucket = single
        } else {
            return .blocked(L("Codex сообщил несколько лимитов, и неясно, какой относится к задаче."))
        }
        guard let bucket else { return .blocked(L("Codex не сообщил лимиты.")) }
        if JSON.truthy(bucket["spendControlReached"]) {
            return .blocked(L("Достигнут лимит расходов аккаунта — нужно ваше решение."))
        }
        if !JSON.isNull(bucket["individualLimit"]) {
            return .blocked(L("На аккаунте действует отдельный лимит — нужно ваше решение."))
        }
        // The schema is explicit: null means "unavailable", and clients must not infer recovery
        // from percentages or reset times. Only a real true permits an automatic continuation.
        let ordinaryRaw = bucket["ordinaryUsageAllowed"]
        let ordinary: Bool?
        let ordinaryKnown: Bool
        if ordinaryRaw == nil || ordinaryRaw is NSNull {
            ordinary = nil
            ordinaryKnown = ordinaryRaw is NSNull
        } else if let flag = JSON.bool(ordinaryRaw) {
            ordinary = flag
            ordinaryKnown = true
        } else {
            return .blocked(L("Codex прислал непонятный ответ о доступности работы."))
        }
        // Only the ordinary window limit may be waited out; any other kind needs the person.
        let flaggedAsReached: Bool
        switch bucket["rateLimitReachedType"] {
        case nil, is NSNull: flaggedAsReached = false
        case let kind as String where kind == "rate_limit_reached": flaggedAsReached = true
        default: return .blocked(L("Codex сообщил незнакомый вид ограничения."))
        }
        // No five-hour window: it has not started since the last reset. Not a reason to give up
        // (that would turn the watch off right when the limit is back): only Codex's own "yes"
        // lets it go on, otherwise read again in a minute.
        if JSON.isNull(bucket["primary"] ?? NSNull()), ordinary != true {
            return .stale(now.addingTimeInterval(60))
        }
        var windows: [(used: Double, resets: Date)] = []
        for raw in [bucket["primary"], bucket["secondary"]] {
            guard let raw, !JSON.isNull(raw) else { continue }
            guard let window = raw as? [String: Any], let used = JSON.number(window["usedPercent"]), (0...100).contains(used),
                  let resets = JSON.number(window["resetsAt"]), resets > 0,
                  let minutes = JSON.number(window["windowDurationMins"]), minutes > 0 else {
                return .blocked(L("Codex прислал лимиты в незнакомом виде."))
            }
            windows.append((used, Date(timeIntervalSince1970: resets)))
        }
        // Wait for the nearest window to turn over, then read again: a weekly window may still be
        // full when the five-hour one has just reset.
        let nextReset = windows.map(\.resets).filter { $0 > now }.min()
        let full = windows.filter { $0.used >= 100 }
        if full.contains(where: { $0.resets <= now }) {
            return .notYet(now.addingTimeInterval(60))
        }
        if let reset = full.map(\.resets).filter({ $0 > now }).min() {
            return .notYet(max(reset.addingTimeInterval(5), now.addingTimeInterval(60)))
        }
        if ordinary == false {
            if let reset = nextReset {
                return .notYet(max(reset.addingTimeInterval(5), now.addingTimeInterval(60)))
            }
            return .stale(now.addingTimeInterval(60))
        }
        if ordinaryKnown && ordinary == nil {
            // The field was null: Codex says it cannot tell yet. Wait for a fresh reading rather
            // than treating percentages as permission.
            return .stale(now.addingTimeInterval(60))
        }
        if flaggedAsReached {
            if let reset = nextReset {
                return .notYet(max(reset.addingTimeInterval(5), now.addingTimeInterval(60)))
            }
            return .stale(now.addingTimeInterval(60))
        }
        if windows.contains(where: { $0.resets <= now }) {
            return .stale(now.addingTimeInterval(60))
        }
        return .available
    }

    /// When to read stale limits again: the time Codex suggests, doubled with each stale reading
    /// in a row (every reading starts `codex app-server`), at most ten minutes.
    static func staleDelay(_ suggested: TimeInterval, readings: Int) -> TimeInterval {
        let factor = pow(2, Double(min(max(readings, 1), 8) - 1))
        return min(600, max(suggested, 1) * factor)
    }

    /// Whether a message the person wrote may be put into the conversation now: only when Codex
    /// stands still with nothing waiting — idle, interrupted, or its last turn failed (by the
    /// limit or otherwise; the app takes a new message then too). "Connecting", "unknown" and
    /// "waiting for an answer" are not an invitation to start a turn behind the app's back.
    static func canReply(_ state: [String: Any], thread: String) -> Bool {
        ["idle", "interrupted", "other_failure", "quota_limited"].contains(decide(state, thread: thread).taskState)
    }

    // MARK: Never twice

    enum Gate: Equatable {
        case proceed
        /// A continuation for this very turn went out moments ago; the app may not show it yet.
        case justSent
        /// A continuation for this turn went out long ago and the turn is still the newest.
        case alreadySent
        /// A send with an unknown outcome is on record: nothing more goes out automatically.
        case uncertain
        case budget
    }

    /// Whether a continuation for `turn` may be prepared at all, from what is on record.
    static func gate(_ data: ResumeData, thread: String, turn: String, maxResumes: Int, now: Date) -> Gate {
        if data.pending(thread) != nil { return .uncertain }
        if let record = data.send(for: thread, turn: turn) {
            return now.timeIntervalSince(record.time) < 120 ? .justSent : .alreadySent
        }
        if data.attempts(thread) >= maxResumes { return .budget }
        return .proceed
    }

    /// Why a watch cannot be switched on, from what is on record; nil if it can. `latestTurn` is
    /// the conversation's newest turn as just read: an unconfirmed send stays blocking until the
    /// conversation has moved past the turn it answered (the person took over).
    static func startRefusal(_ data: ResumeData, thread: String, maxResumes: Int, latestTurn: String?) -> String? {
        if let pending = data.pending(thread), latestTurn == nil || latestTurn == pending.failedTurn {
            return L("Прошлое продолжение не подтвердилось. Откройте диалог и проверьте его — автоматически туда ничего не отправится, пока вы сами не продолжите работу.")
        }
        let used = data.attempts(thread)
        if used >= maxResumes {
            return L("Попытки для этого диалога уже использованы (%@ из %@). Увеличьте число попыток.", "\(used)", "\(maxResumes)")
        }
        return nil
    }

    // MARK: The message

    static var continuation: String {
        L("Лимит снова доступен. Продолжи, пожалуйста, прерванную работу в этой же сессии. Сначала проверь, что уже сделано и что сейчас в рабочей папке. Не повторяй выполненные шаги, не расширяй задачу и не обходи подтверждения. Если работа уже закончена или нужно моё решение — прямо скажи об этом и остановись.")
    }

    static func isThreadId(_ text: String) -> Bool {
        UUID(uuidString: text) != nil && text.count == 36
    }
}
