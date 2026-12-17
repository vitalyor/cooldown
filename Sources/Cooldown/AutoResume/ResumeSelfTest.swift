import Foundation

/// Checks of the auto-continue rules on made-up states, without talking to the Codex app.
enum ResumeSelfTest {
    static let thread = "01a1301d-cd1b-70f3-b49a-501ba6c9b04d"

    static func run() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ name: String) { if !condition { failures.append("auto-continue: " + name) } }

        // A live state in the newer form (turn history), with the latest turn as given.
        func state(_ latest: [String: Any], older: [[String: Any]] = [], change: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
            var entities: [String: Any] = [:]
            var entries: [[String: Any]] = []
            for (index, turn) in (older + [latest]).enumerated() {
                entities["k\(index)"] = turn
                entries.append(["key": "k\(index)", "value": "k\(index)"])
            }
            var value: [String: Any] = [
                "id": thread, "hostId": "local", "ephemeral": false, "resumeState": "resumed", "cwd": "/tmp/project",
                "latestModel": "gpt-test", "requests": [Any](), "threadGoal": NSNull(), "queuedFollowUps": NSNull(),
                "threadGoalResumeConfirmation": NSNull(), "threadRuntimeStatus": ["type": "systemError"],
                "turnHistory": ["kind": "canonical", "history": [
                    "islands": [["entries": entries, "newerBoundary": ["status": "exhausted"]]],
                    "entitiesByKey": entities]],
            ]
            change(&value)
            return value
        }
        let limitFailure: [String: Any] = ["turnId": "turn-9", "status": "failed", "error": ["codexErrorInfo": "usageLimitExceeded", "message": "limit"]]
        func decide(_ value: [String: Any]) -> ResumeRules.Verdict { ResumeRules.decide(value, thread: thread) }

        // Deciding.
        let ready = decide(state(limitFailure))
        expect(ready.action == .send && ready.taskState == "quota_limited" && ready.failedTurn == "turn-9", "a turn stopped by the limit is continued")
        expect(decide(state(["turnId": "t", "status": "failed", "error": ["codexErrorInfo": "UsageLimitExceeded"]])).action == .send,
               "the other spelling of the limit code counts")
        expect(decide(state(["turnId": "t", "status": "failed", "error": ["codexErrorInfo": "other", "message": "usage limit exceeded"]])).taskState == "other_failure",
               "the limit is never read from text")
        expect(decide(state(["turnId": "t", "status": "inProgress"])).action == .wait, "a running turn is waited for")
        expect(decide(state(["turnId": "t", "status": "completed"], change: { $0["threadRuntimeStatus"] = ["type": "idle"] })).taskState == "idle",
               "a finished turn stops the watch")
        expect(decide(state(["turnId": "t", "status": "completed"], change: { $0["threadGoal"] = ["status": "active"] })).action == .wait,
               "a finished turn with an active goal is waited for")
        expect(decide(state(limitFailure) { $0["threadGoal"] = ["status": "paused"] }).taskState == "needs_attention", "an inactive goal needs the person")
        expect(decide(state(["turnId": "t", "status": "interrupted"])).taskState == "interrupted", "an interrupted turn is left alone")
        expect(decide(state(limitFailure) { $0["hostId"] = "remote" }).taskState == "unsupported", "only conversations on this Mac")
        expect(decide(state(limitFailure) { $0["ephemeral"] = true }).taskState == "unsupported", "unsaved conversations are not supported")
        expect(decide(state(limitFailure) { $0["ephemeral"] = nil; $0["rolloutPath"] = "/x.jsonl" }).action == .send, "a saved file counts as persistent")
        expect(decide(state(limitFailure) { $0["ephemeral"] = nil }).taskState == "unsupported", "unknown persistence is not supported")
        expect(decide(state(limitFailure) { $0["resumeState"] = "loading" }).taskState == "connecting", "a loading conversation is waited for")
        expect(decide(state(limitFailure) { $0["requests"] = nil }).action == .stop, "missing requests stop")
        expect(decide(state(limitFailure) { $0["queuedFollowUps"] = [["text": "next"]] }).taskState == "needs_attention", "a queued message stops")
        expect(decide(state(limitFailure) { $0["queuedFollowUps"] = [Any]() }).action == .send, "an empty queue is no queue")
        expect(decide(state(limitFailure) { $0["threadGoalResumeConfirmation"] = true }).taskState == "needs_attention", "a confirmation stops")
        expect(decide(state(limitFailure) { $0["threadRuntimeStatus"] = ["type": "active", "activeFlags": ["waitingOnApproval"]] }).taskState == "needs_attention",
               "a blocked active turn needs the person")
        expect(decide(state(limitFailure) { $0["threadRuntimeStatus"] = ["type": "active", "activeFlags": [Any]()] }).taskState == "running",
               "an active turn is waited for")
        expect(decide(state(limitFailure) { $0["threadRuntimeStatus"] = ["type": "starting"] }).taskState == "connecting", "transitional runtime waits")
        expect(decide(state(limitFailure) { $0["threadRuntimeStatus"] = nil }).action == .stop, "missing runtime stops")
        expect(decide(state(["status": "failed", "error": ["codexErrorInfo": "usageLimitExceeded"]])).action == .stop, "a turn without id stops")
        expect(decide(state(limitFailure) {
            var history = $0["turnHistory"] as! [String: Any]
            var body = history["history"] as! [String: Any]
            var islands = body["islands"] as! [[String: Any]]
            islands[0]["newerBoundary"] = ["status": "hasMore"]
            body["islands"] = islands; history["history"] = body; $0["turnHistory"] = history
        }).taskState == "unknown", "a partial history is not trusted")
        expect(decide(state(limitFailure) { $0["turnHistory"] = nil; $0["turns"] = [["turnId": "a", "status": "completed"], limitFailure] }).failedTurn == "turn-9",
               "the older turns array works too")

        // Requests and the known leftover.
        let approval: [String: Any] = ["id": 4, "method": "item/commandExecution/requestApproval", "params": ["threadId": thread]]
        expect(decide(state(limitFailure) { $0["requests"] = [approval] }).taskState == "needs_attention", "a pending approval stops")
        func picker(_ turn: String) -> [String: Any] {
            ["id": "p", "method": "item/tool/call",
             "params": ["namespace": "codex_app", "tool": "setup_codex_context_picker", "threadId": thread, "turnId": turn]]
        }
        let interrupted: [String: Any] = ["turnId": "turn-3", "status": "interrupted"]
        let completed: [String: Any] = ["turnId": "turn-4", "status": "completed"]
        expect(decide(state(limitFailure, older: [interrupted]) { $0["requests"] = [picker("turn-3")] }).action == .send,
               "the picker left by an older interrupted turn is ignored")
        expect(decide(state(limitFailure, older: [completed]) { $0["requests"] = [picker("turn-4")] }).taskState == "needs_attention",
               "a picker of a completed turn still counts")
        expect(decide(state(limitFailure, older: [interrupted]) { $0["requests"] = [picker("turn-9")] }).taskState == "needs_attention",
               "a picker of the latest turn still counts")
        expect(decide(state(limitFailure, older: [interrupted]) { $0["requests"] = [picker("turn-3"), approval] }).taskState == "needs_attention",
               "the leftover does not hide a real request")

        // What must not change while waiting.
        let base = ResumeRules.fingerprint(state(limitFailure))
        expect(base != nil && base == ResumeRules.fingerprint(state(limitFailure)), "the same state gives the same fingerprint")
        expect(base != ResumeRules.fingerprint(state(limitFailure) { $0["latestModel"] = "other" }), "a model change is noticed")
        expect(base != ResumeRules.fingerprint(state(limitFailure) { $0["cwd"] = "/elsewhere" }), "a folder change is noticed")
        expect(base == ResumeRules.fingerprint(state(limitFailure) { $0["unreadMessageCount"] = 3 }), "unrelated fields do not matter")

        // Saved history allows watching, never sending.
        expect(ResumeRules.judgeHistory(["ephemeral": false, "turns": [["id": "a", "status": "failed", "error": ["codexErrorInfo": "usageLimitExceeded"]]]]).state == "quota_limited",
               "saved history sees the limit")
        expect(ResumeRules.judgeHistory(["ephemeral": false, "turns": [Any]()]).state == "empty", "an empty history")
        expect(ResumeRules.judgeHistory(["ephemeral": false]).state == "unknown", "an unreadable history")

        // Apps without the local socket: decided from the saved conversation.
        do {
            let launch = Date(timeIntervalSince1970: 1_000_000)
            func saved(_ turn: [String: Any], written: Date? = nil, queue: [[String: Any]] = [], goal: Any? = nil) -> [String: Any] {
                let thread: [String: Any] = ["id": thread, "ephemeral": false, "path": "/x", "cwd": "/w", "model": "m", "turns": [turn]]
                return ResumeRules.savedState(ResumeRules.markRunning(thread, appSince: launch, written: written, now: launch + 5000), queue: queue, goal: goal)
            }
            let working: [String: Any] = ["id": "t", "status": "interrupted", "completedAt": NSNull(), "startedAt": 1_000_100]
            func with(_ change: (inout [String: Any]) -> Void) -> [String: Any] { var turn = working; change(&turn); return turn }
            func task(_ state: [String: Any]) -> String { ResumeRules.decide(state, thread: thread).taskState }
            expect(task(saved(working)) == "running", "saved: a turn without an end, started by this app, is at work")
            expect(!ResumeRules.canReply(saved(working), thread: thread), "saved: nothing is sent into a working chat")
            expect(task(saved(with { $0["completedAt"] = 1_000_200 })) == "interrupted", "saved: a stopped turn has an end")
            expect(task(saved(with { $0["startedAt"] = 900_000 })) == "interrupted", "saved: left over from an app that died")
            expect(task(saved(with { $0["startedAt"] = 900_000 }, written: launch + 4900)) == "running", "saved: a terminal session still writing")
            let limited: [String: Any] = ["id": "t", "status": "failed", "completedAt": 1_000_200, "error": ["codexErrorInfo": "usageLimitExceeded"]]
            let stopped = saved(limited)
            expect(ResumeRules.decide(stopped, thread: thread).action == .send && ResumeRules.decide(stopped, thread: thread).failedTurn == "t", "saved: stopped by the limit")
            expect(ResumeRules.decide(saved(limited, queue: [["id": "q"]]), thread: thread).action == .stop, "saved: the person's own message waits: nothing is added")
            expect(ResumeRules.decide(saved(limited, goal: ["status": "paused"]), thread: thread).action == .stop, "saved: a paused goal is the person's to decide")
            let print = ResumeRules.fingerprint(stopped) ?? "", live = ResumeRules.fingerprint(state(limitFailure)) ?? ""
            expect(ResumeRules.comparable(print, print) && !ResumeRules.comparable(print, live), "fingerprints of saved and live states are not compared")
            let mine: [String: Any] = ["turns": [["id": "a", "items": [["type": "userMessage", "clientId": "m1"]]], ["id": "b", "items": [["type": "agentMessage"]]]]]
            expect(ResumeRules.turn(with: "m1", in: mine) == "a" && ResumeRules.turn(with: "m2", in: mine) == nil, "our message is found by its id")
        }

        // Limits.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func bucket(_ used: Double, resets: Double = 1_800_003_600, change: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
            var value: [String: Any] = ["limitId": "codex", "primary": ["usedPercent": used, "resetsAt": resets, "windowDurationMins": 300],
                                        "secondary": ["usedPercent": 10, "resetsAt": 1_800_500_000, "windowDurationMins": 10080],
                                        "rateLimitReachedType": NSNull(), "spendControlReached": false, "individualLimit": NSNull()]
            change(&value)
            return ["rateLimits": value, "rateLimitsByLimitId": ["codex": value]]
        }
        expect(ResumeRules.judgeLimits(bucket(40), now: now) == .available, "limits available")
        expect(ResumeRules.judgeLimits(bucket(40) { $0["ordinaryUsageAllowed"] = true }, now: now) == .available,
               "ordinary usage allowed explicitly")
        expect(ResumeRules.judgeLimits(bucket(100), now: now) == .notYet(Date(timeIntervalSince1970: 1_800_003_605)), "a full window waits for its reset")
        expect(ResumeRules.judgeLimits(bucket(100, resets: 1_799_999_990), now: now) == .notYet(now.addingTimeInterval(60)), "a passed reset waits at least a minute")
        expect(ResumeRules.judgeLimits(bucket(30, resets: 1_799_999_000), now: now) == .stale(now.addingTimeInterval(60)), "a passed reset below 100% is stale")
        expect(ResumeRules.judgeLimits(bucket(30) { $0["rateLimitReachedType"] = "rate_limit_reached" }, now: now) == .notYet(Date(timeIntervalSince1970: 1_800_003_605)),
               "a reached flag waits for the future reset")
        expect(ResumeRules.judgeLimits(bucket(30) { $0["ordinaryUsageAllowed"] = false }, now: now) == .notYet(Date(timeIntervalSince1970: 1_800_003_605)),
               "ordinary usage not allowed waits for the reset")
        expect(ResumeRules.judgeLimits(bucket(30) { $0["ordinaryUsageAllowed"] = NSNull() }, now: now) == .stale(now.addingTimeInterval(60)),
               "a null ordinary usage answer is unknown, not available")
        if case .blocked = ResumeRules.judgeLimits(bucket(30) { $0["ordinaryUsageAllowed"] = "yes" }, now: now) {} else {
            failures.append("auto-continue: a malformed ordinary usage answer blocks")
        }
        if case .blocked = ResumeRules.judgeLimits(bucket(30) { $0["spendControlReached"] = true }, now: now) {} else { failures.append("auto-continue: spend control blocks") }
        if case .blocked = ResumeRules.judgeLimits(bucket(30) { $0["individualLimit"] = ["x": 1] }, now: now) {} else { failures.append("auto-continue: an individual limit blocks") }
        if case .blocked = ResumeRules.judgeLimits(bucket(30) { $0["rateLimitReachedType"] = "workspace_owner_limit" }, now: now) {} else { failures.append("auto-continue: unknown reached type blocks") }
        expect(ResumeRules.judgeLimits(bucket(30) { $0["primary"] = NSNull() }, now: now) == .stale(now.addingTimeInterval(60)),
               "a window not started yet waits for Codex to say yes")
        expect(ResumeRules.judgeLimits(bucket(30) { $0["primary"] = NSNull(); $0["ordinaryUsageAllowed"] = true }, now: now) == .available,
               "a window not started yet, and Codex says yes")
        if case .blocked = ResumeRules.judgeLimits(bucket(30) { $0["primary"] = ["usedPercent": "30", "resetsAt": 1, "windowDurationMins": 300] }, now: now) {} else {
            failures.append("auto-continue: invalid window blocks")
        }
        let other = (bucket(30)["rateLimits"] as! [String: Any])
        if case .blocked = ResumeRules.judgeLimits(["rateLimitsByLimitId": ["a": other, "b": other]], now: now) {} else { failures.append("auto-continue: unclear buckets block") }
        var both = bucket(40)
        both["rateLimitsByLimitId"] = ["codex": bucket(40)["rateLimits"]!, "other": bucket(100)["rateLimits"]!]
        expect(ResumeRules.judgeLimits(both, now: now) == .available, "Codex's own bucket is chosen")
        expect(ResumeRules.judgeLimits(["rateLimits": bucket(100)["rateLimits"]!], now: now) != .available, "a single bucket works too")

        // Never twice, and an unknown outcome blocks for good.
        var data = ResumeData()
        expect(ResumeRules.gate(data, thread: thread, turn: "turn-9", maxResumes: 2, now: now) == .proceed, "a first send may go")
        data.sends.append(.init(threadId: thread, failedTurn: "turn-9", messageId: "m1", state: "confirmed", newTurn: "turn-10", time: now))
        expect(ResumeRules.gate(data, thread: thread, turn: "turn-9", maxResumes: 5, now: now.addingTimeInterval(30)) == .justSent, "just sent: keep watching")
        expect(ResumeRules.gate(data, thread: thread, turn: "turn-9", maxResumes: 5, now: now.addingTimeInterval(600)) == .alreadySent, "one continuation per failed turn")
        expect(ResumeRules.gate(data, thread: thread, turn: "turn-11", maxResumes: 1, now: now) == .budget, "attempts run out")
        expect(ResumeRules.gate(data, thread: thread, turn: "turn-11", maxResumes: 2, now: now) == .proceed, "a new failure may be continued")
        data.sends.append(.init(threadId: thread, failedTurn: "turn-11", messageId: "m2", state: "pending", newTurn: nil, time: now))
        expect(ResumeRules.gate(data, thread: thread, turn: "turn-12", maxResumes: 9, now: now.addingTimeInterval(9999)) == .uncertain, "an unknown outcome blocks sending")
        expect(ResumeRules.startRefusal(data, thread: thread, maxResumes: 9, latestTurn: "turn-11") != nil, "an unknown outcome blocks starting again")
        expect(ResumeRules.startRefusal(data, thread: thread, maxResumes: 9, latestTurn: nil) != nil, "an unknown outcome blocks without fresh data")
        expect(ResumeRules.startRefusal(data, thread: thread, maxResumes: 9, latestTurn: "turn-14") == nil, "the person took over: may start again")
        expect(ResumeRules.startRefusal(data, thread: thread, maxResumes: 2, latestTurn: "turn-14") != nil, "used attempts block starting")

        // The store keeps a send intent across a restart, and one copy holds a conversation.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ResumeStore(folder: folder, legacy: nil)
        do {
            try store.update { $0.sends.append(.init(threadId: thread, failedTurn: "t", messageId: "m", state: "pending", newTurn: nil, time: now)) }
            let again = try ResumeStore(folder: folder, legacy: nil).load()
            expect(again.pending(thread)?.messageId == "m", "a send intent survives a restart")
            var info = stat()
            expect(stat(folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700, "the store folder is private")
            expect(stat(folder.appendingPathComponent("state.json").path, &info) == 0 && info.st_mode & 0o777 == 0o600, "the store file is private")
        } catch {
            failures.append("auto-continue: store works (\(error.localizedDescription))")
        }
        let other1 = ResumeStore(folder: folder, legacy: nil)
        expect(store.claim(thread), "a conversation can be claimed")
        expect(!other1.claim(thread), "a claimed conversation is refused to another copy")
        store.release(thread)
        expect(other1.claim(thread), "a released conversation can be claimed")
        other1.release(thread)

        // A reply from the phone: allowed whenever Codex stands still, a failed turn included.
        expect(ResumeRules.canReply(state(["turnId": "t", "status": "failed", "error": ["codexErrorInfo": "other"]]), thread: thread)
               && ResumeRules.canReply(state(limitFailure), thread: thread)
               && ResumeRules.canReply(state(["turnId": "t", "status": "completed"]), thread: thread), "a reply goes into a stopped or failed chat")
        expect(!ResumeRules.canReply(state(["turnId": "t", "status": "inProgress"]), thread: thread)
               && !ResumeRules.canReply(state(limitFailure) { $0["requests"] = [["id": 1]] }, thread: thread), "a reply never goes into a working or waiting chat")
        // Stale limit readings are asked for less and less often, at most every ten minutes.
        expect(ResumeRules.staleDelay(60, readings: 1) == 60 && ResumeRules.staleDelay(60, readings: 3) == 240
               && ResumeRules.staleDelay(60, readings: 50) == 600, "stale limits back off up to ten minutes")

        // The app-server's answers: a line of many megabytes in small chunks is found whole, and
        // the lines after it too.
        var lines = LineBuffer()
        let chunk = Data(repeating: UInt8(ascii: "x"), count: 64 << 10)
        var early = false
        for _ in 0..<128 {
            lines.append(chunk)
            if lines.next() != nil { early = true }
        }
        lines.append(Data("x\n{}\nrest".utf8))
        let big = lines.next(), small = lines.next(), partial = lines.next()
        lines.append(Data("\n".utf8))
        expect(!early && big?.count == (128 << 16) + 1 && small == Data("{}".utf8) && partial == nil && lines.next() == Data("rest".utf8),
               "a huge app-server line is read whole, the next ones too")

        // A session event line whose head ends in the middle of a Cyrillic letter is still seen.
        let head = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"last_agent_message\":\"" // l10n:skip
        let padded = head + String(repeating: "a", count: 155 - head.utf8.count) + "Готово, всё сделано\"}}" // l10n:skip
        expect(CodexFinishWatcher.eventKind(Data(padded.utf8)) == "complete", "an event line cut inside a letter is not dropped")
        expect(CodexFinishWatcher.eventKind(Data("{\"type\":\"response_item\"}".utf8)) == nil, "other lines are not events") // l10n:skip

        // Scheduled tasks: two Cooldown copies keep each other's changes.
        let first = ScheduledTask(prompt: "a", folder: "/tmp", canEdit: false), second = ScheduledTask(prompt: "b", folder: "/tmp", canEdit: false)
        var ranElsewhere = first
        ranElsewhere.state = .done
        var cancelledHere = second
        cancelledHere.state = .cancelled
        let added = ScheduledTask(prompt: "c", folder: "/tmp", canEdit: false)
        let merged = ScheduledRunner.merge(disk: [ranElsewhere, second], base: [first, second], mine: [added, first, cancelledHere])
        expect(merged.map(\.id) == [added.id, first.id, second.id] && merged[1].state == .done && merged[2].state == .cancelled,
               "scheduled tasks: changes of the other copy and of this one are both kept")
        expect(ScheduledRunner.merge(disk: [first, second], base: [first, second], mine: [first]).map(\.id) == [first.id],
               "scheduled tasks: a removed task stays removed")

        // Small helpers the other parts rely on.
        expect(JSON.isBool(true as NSNumber) && !JSON.isBool(1 as NSNumber), "booleans are not numbers")
        expect(JSON.canonical(["b": 1, "a": 2]) == JSON.canonical(["a": 2, "b": 1]), "stable serialisation")
        expect(ResumeRules.isThreadId(thread) && !ResumeRules.isThreadId("01a1301d"), "only exact ids")
        expect(CodexConversation(id: "x", name: "  ", preview: nil, cwd: nil, updatedAt: nil, archived: false).title == L("Без названия"), "untitled")
        return failures
    }
}
