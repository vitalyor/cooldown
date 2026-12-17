import Darwin
import Foundation

/// Codex's requests (permissions, questions) as cards you can answer. While a Codex conversation
/// works, Cooldown follows it the way the app's own extra windows do and sees its pending
/// requests the moment they appear. An answer is sent through the same follower commands those
/// windows use, only after a fresh read shows the very same request still waiting.
final class CodexRequestWatcher: @unchecked Sendable {
    static let shared = CodexRequestWatcher()

    private let lock = NSLock()
    private var wanted = Set<String>()
    private var _live = false
    private let wake = DispatchSemaphore(value: 0)
    private var started = false

    /// Connected and following: the hook-based "Codex is waiting" card is not needed then.
    var live: Bool { lock.lock(); defer { lock.unlock() }; return _live }

    func start() {
        guard !started else { return }
        started = true
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "cooldown.codex-requests"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// The conversations worth following: those working or waiting right now.
    func follow(_ ids: Set<String>) {
        lock.lock()
        let changed = ids != wanted
        wanted = ids
        lock.unlock()
        if changed { wake.signal() }
    }

    /// How many requests each followed conversation has open, from its latest snapshot.
    private var openRequests: [String: Int] = [:]
    /// Requests open in a conversation as Codex itself reports them; nil when it is not followed.
    func openCount(_ thread: String) -> Int? { lock.lock(); defer { lock.unlock() }; return openRequests[thread] }
    private func setOpen(_ thread: String, _ count: Int?) { lock.lock(); openRequests[thread] = count; lock.unlock() }

    private func currentWanted() -> Set<String> { lock.lock(); defer { lock.unlock() }; return wanted }
    private func setLive(_ value: Bool) { lock.lock(); _live = value; lock.unlock() }

    // MARK: Following

    private struct Followed {
        var owner: String
        var lastSnapshot = Date.distantPast
        var wantsSnapshot = false
        var lastAsked = Date.distantPast
    }

    private func loop() {
        while true {
            let ids = currentWanted()
            guard !ids.isEmpty, CodexApp.url != nil, CodexApp.isRunning else {
                setLive(false)
                _ = wake.wait(timeout: .now() + 30)
                continue
            }
            let connection = CodexIPCConnection(timeout: 8)
            do {
                try connection.open()
                try follow(on: connection)
            } catch CodexIPCError.unavailable {
                // Newer apps have no socket: their requests come through the permission hook (ClaudeAsks).
                connection.close()
                setLive(false)
                _ = wake.wait(timeout: .now() + 60)
                continue
            } catch {
                AgentActivity.trace("codex requests: \(error.localizedDescription)")
            }
            connection.close()
            setLive(false)
            _ = wake.wait(timeout: .now() + 5)
        }
    }

    private func follow(on connection: CodexIPCConnection) throws {
        var unavailableNoted = Set<String>()
        var followed: [String: Followed] = [:]
        defer {
            for (id, entry) in followed { try? connection.setFollowing(id, owner: entry.owner, false) }
            for id in followed.keys { setOpen(id, nil) }
            // Cards of conversations no longer followed (turn over, Codex quit) would otherwise stay
            // forever; those still wanted keep theirs until the next connection refreshes them.
            let wanted = currentWanted(), running = CodexApp.isRunning
            let gone = followed.keys.filter { !running || !wanted.contains($0) }
            if !gone.isEmpty {
                lock.lock()
                for key in firstSeen.keys where gone.contains(where: { key.hasPrefix(Self.prefix($0)) }) { firstSeen[key] = nil }
                lock.unlock()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { for id in gone { RequestCenter.shared.resolveAll(prefix: Self.prefix(id), except: []) } }
                }
            }
        }
        connection.onBroadcast = { message in
            guard message["method"] as? String == "thread-stream-state-changed",
                  let params = message["params"] as? [String: Any], params["hostId"] as? String == "local",
                  let thread = params["conversationId"] as? String, var entry = followed[thread],
                  message["sourceClientId"] as? String == entry.owner,
                  let change = params["change"] as? [String: Any] else { return }
            switch change["type"] as? String {
            case "snapshot":
                if let state = change["conversationState"] as? [String: Any], state["id"] as? String == thread {
                    AgentActivity.trace("codex requests: snapshot \(thread.prefix(8)), \((state["requests"] as? [Any])?.count ?? 0) waiting")
                    entry.lastSnapshot = Date()
                    entry.wantsSnapshot = false
                    self.evaluate(thread, state)
                }
            case "patches":
                // Only a change to the requests needs a fresh look; the text streaming by does not.
                if Self.touchesRequests(change["patches"]) { entry.wantsSnapshot = true }
            default:
                entry.wantsSnapshot = true
            }
            followed[thread] = entry
        }
        setLive(true)
        var lastOwnerCheck = Date()
        // A conversation no window has (a terminal or `codex exec` session) is asked about again
        // after a while, not every round: each such question costs the app seconds.
        var askAgain: [String: Date] = [:]
        // Asking for the running apps is not free; once a second is enough while messages stream in.
        var running = true, runningChecked = Date.distantPast
        while true {
            let wanted = currentWanted()
            if Date().timeIntervalSince(runningChecked) >= 1 {
                running = CodexApp.isRunning
                runningChecked = Date()
            }
            if wanted.isEmpty || !running { break }
            // Start following new conversations; let go of finished ones.
            for id in wanted where followed[id] == nil && (askAgain[id] ?? .distantPast) <= Date() {
                do {
                    let owner = try connection.discoverOwner(id)
                    followed[id] = Followed(owner: owner, wantsSnapshot: true)
                    askAgain[id] = nil
                    AgentActivity.trace("codex requests: following \(id.prefix(8))")
                } catch CodexIPCError.threadUnavailable {
                    if unavailableNoted.insert(id).inserted { AgentActivity.trace("codex requests: \(id.prefix(8)) not open in the app") }
                    askAgain[id] = Date().addingTimeInterval(20)
                    continue   // not open in the app right now
                }
            }
            askAgain = askAgain.filter { wanted.contains($0.key) }
            for (id, entry) in followed where !wanted.contains(id) {
                try? connection.setFollowing(id, owner: entry.owner, false)
                followed[id] = nil
                setOpen(id, nil)
                DispatchQueue.main.async { MainActor.assumeIsolated { RequestCenter.shared.resolveAll(prefix: Self.prefix(id), except: []) } }
            }
            // The owner window may change (a conversation moved to another window).
            if Date().timeIntervalSince(lastOwnerCheck) > 60 {
                lastOwnerCheck = Date()
                for (id, entry) in followed {
                    if let owner = try? connection.discoverOwner(id), owner != entry.owner {
                        followed[id] = Followed(owner: owner, wantsSnapshot: true)
                    }
                }
            }
            // A fresh full state: stop and start following, and the owner sends a snapshot.
            for (id, entry) in followed where entry.wantsSnapshot && Date().timeIntervalSince(entry.lastAsked) > 0.8 {
                followed[id]?.lastAsked = Date()
                followed[id]?.wantsSnapshot = false
                try connection.setFollowing(id, owner: entry.owner, false)
                try connection.setFollowing(id, owner: entry.owner, true)
            }
            var item = pollfd(fd: connection.descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, 1000)
            if ready > 0 { try connection.read(deadline: Date().addingTimeInterval(8)) }
            if ready < 0 && errno != EINTR { throw CodexIPCError.connection(L("Соединение с приложением разорвано")) }
        }
    }

    static func touchesRequests(_ patches: Any?) -> Bool {
        guard let patches = patches as? [Any] else { return true }
        for patch in patches {
            guard let patch = patch as? [String: Any] else { return true }
            if let path = patch["path"] as? [Any] {
                if path.isEmpty || path.first as? String == "requests" { return true }
            } else if let path = patch["path"] as? String {
                if path.isEmpty || path == "/" || path.hasPrefix("/requests") { return true }
            } else {
                return true
            }
        }
        return false
    }

    static func prefix(_ thread: String) -> String { "codex|\(thread)|" }

    static func requestKey(_ thread: String, _ id: Any?) -> String? {
        switch id {
        case let text as String: return prefix(thread) + text
        case let number as NSNumber where !JSON.isBool(number): return prefix(thread) + number.stringValue
        default: return nil
        }
    }

    // MARK: Requests → cards

    /// Requests first seen at, so Codex's own reviewer ("approve for me") gets its few seconds first.
    private var firstSeen: [String: Date] = [:]

    private func evaluate(_ thread: String, _ state: [String: Any]) {
        let title = (state["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? CodexThreadIndex.thread(id: thread)?.title ?? L("Диалог Codex")
        let requests = state["requests"] as? [Any] ?? []
        setOpen(thread, requests.count)
        var keys = Set<String>()
        var cards: [(AgentRequest, [String: Any])] = []
        for raw in requests {
            guard let request = raw as? [String: Any], let key = Self.requestKey(thread, request["id"]),
                  let card = Self.card(request, thread: thread, key: key, title: title) else { continue }
            keys.insert(key)
            cards.append((card, request))
        }
        if !requests.isEmpty || !cards.isEmpty {
            let kinds = requests.map { (($0 as? [String: Any])?["type"] as? String) ?? (($0 as? [String: Any])?["method"] as? String) ?? "?" }
            AgentActivity.trace("codex requests \(thread.prefix(8)): \(kinds) → \(cards.count) cards")
        }
        lock.lock()
        for key in firstSeen.keys where key.hasPrefix(Self.prefix(thread)) && !keys.contains(key) { firstSeen[key] = nil }
        for key in keys where firstSeen[key] == nil { firstSeen[key] = Date() }
        lock.unlock()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                RequestCenter.shared.resolveAll(prefix: Self.prefix(thread), except: keys)
                for (card, request) in cards { self.post(card, request: request, thread: thread, attempt: 0) }
            }
        }
    }

    @MainActor
    private func post(_ card: AgentRequest, request: [String: Any], thread: String, attempt: Int) {
        if RequestCenter.shared.isPending(card.key) {
            // Already on a card; keep its answer bound to the same request.
            ToastController.shared.dismiss(key: "wait-codex:\(thread)")
            RequestCenter.shared.post(card, open: { CodexApp.open(thread: thread) }, respond: Self.responder(thread, request))
            return
        }
        lock.lock(); let seen = firstSeen[card.key]; lock.unlock()
        guard let seen else { return }   // gone in the meantime
        let method = request["method"] as? String ?? ""
        let reviewable = method.hasSuffix("/requestApproval")
        // "Approve for me": Codex's reviewer usually answers within seconds; give it that time.
        if reviewable && attempt < 18 {
            let age = Date().timeIntervalSince(seen)
            if age < 4 || CodexThreadIndex.reviewerActive(since: seen.addingTimeInterval(-3)) {
                DispatchQueue.main.asyncAfter(deadline: .now() + (age < 4 ? 4 - age : 5)) {
                    self.post(card, request: request, thread: thread, attempt: attempt + 1)
                }
                return
            }
        }
        ToastController.shared.dismiss(key: "wait-codex:\(thread)")
        RequestCenter.shared.post(card, open: { CodexApp.open(thread: thread) }, respond: Self.responder(thread, request))
    }

    /// What the card says and offers, by the kind of request. Unknown kinds still get a card
    /// that opens the chat, so nothing waits unnoticed.
    static func card(_ request: [String: Any], thread: String, key: String, title: String) -> AgentRequest? {
        let method = request["method"] as? String ?? ""
        let params = request["params"] as? [String: Any] ?? [:]
        let open = RequestChoice(id: "open", title: L("Открыть чат"), role: .open)
        let approve = [RequestChoice(id: "accept", title: L("Разрешить"), role: .allow),
                       RequestChoice(id: "acceptForSession", title: L("На всю сессию"), role: .allow),
                       RequestChoice(id: "decline", title: L("Отклонить"), role: .decline),
                       open,
                       RequestChoice(id: "cancel", title: L("Отклонить и остановить"), role: .decline, extra: true)]
        func make(_ headline: String, _ detail: String?, _ choices: [RequestChoice]) -> AgentRequest {
            AgentRequest(key: key, provider: .codex, chat: "«\(title)»", headline: headline, detail: detail,
                         choices: choices, appBundleIDs: [CodexApp.bundleId], threadId: thread)
        }
        func lines(_ parts: [String?]) -> String? {
            let text = parts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
            return text.isEmpty ? nil : text
        }
        switch method {
        case "item/commandExecution/requestApproval":
            let cwd = (params["cwd"] as? String).map { L("в ") + ($0 as NSString).abbreviatingWithTildeInPath }
            let network = (params["networkApprovalContext"] as? [String: Any])?["host"] as? String
            return make(network != nil ? L("Codex просит доступ в сеть") : L("Codex хочет выполнить команду"),
                        lines([params["command"] as? String, network.map { L("сеть: %@", "\($0)") }, cwd, params["reason"] as? String]), approve)
        case "item/fileChange/requestApproval":
            let root = (params["grantRoot"] as? String).map { L("запись в ") + ($0 as NSString).abbreviatingWithTildeInPath }
            return make(L("Codex хочет изменить файлы"), lines([root, params["reason"] as? String]), approve)
        case "item/permissions/requestApproval":
            return make(L("Codex просит дополнительные права"), lines([describe(params["permissions"]), params["reason"] as? String]),
                        [RequestChoice(id: "grant", title: L("Разрешить"), role: .allow),
                         RequestChoice(id: "grantSession", title: L("На всю сессию"), role: .allow),
                         RequestChoice(id: "deny", title: L("Отклонить"), role: .decline), open])
        case "item/tool/requestUserInput":
            let questions = params["questions"] as? [[String: Any]] ?? []
            // One question with ready answers fits a card; a secret one or a form never does.
            if questions.count == 1, let question = questions.first, JSON.bool(question["isSecret"]) != true,
               let options = question["options"] as? [[String: Any]], !options.isEmpty {
                var choices = options.enumerated().compactMap { index, option -> RequestChoice? in
                    guard let label = option["label"] as? String else { return nil }
                    let note = (option["description"] as? String).flatMap { $0.isEmpty ? nil : " — " + $0 } ?? ""
                    return RequestChoice(id: "option:\(index)", title: label + note)
                }
                choices.append(RequestChoice(id: "open", title: JSON.bool(question["isOther"]) == true ? L("Свой ответ в чате") : L("Открыть чат"), role: .open))
                return make(L("Codex спрашивает"), question["question"] as? String, choices)
            }
            // A question answered in words: a field on the card.
            if questions.count == 1, let question = questions.first, JSON.bool(question["isSecret"]) != true {
                return make(L("Codex спрашивает"), question["question"] as? String,
                            [RequestChoice(id: "input", title: L("Ваш ответ"), role: .input), RequestChoice(id: "open", title: L("Ответить в чате"), role: .open)])
            }
            // Several questions: one after another on the same card, ready answers as buttons and
            // a field for those answered in words.
            let steps = questions.map { question -> RequestStep? in
                guard JSON.bool(question["isSecret"]) != true else { return nil }
                let options = question["options"] as? [[String: Any]] ?? []
                if options.isEmpty {
                    return RequestStep(headline: L("Codex спрашивает"), detail: question["question"] as? String,
                                       choices: [RequestChoice(id: "input", title: L("Ваш ответ"), role: .input),
                                                 RequestChoice(id: "open", title: L("Ответить в чате"), role: .open)])
                }
                var choices = options.enumerated().compactMap { index, option -> RequestChoice? in
                    guard let label = option["label"] as? String else { return nil }
                    let note = (option["description"] as? String).flatMap { $0.isEmpty ? nil : " — " + $0 } ?? ""
                    return RequestChoice(id: "option:\(index)", title: label + note)
                }
                choices.append(RequestChoice(id: "open", title: L("Ответить в чате"), role: .open))
                return RequestStep(headline: L("Codex спрашивает"), detail: question["question"] as? String, choices: choices)
            }
            if questions.count > 1, steps.allSatisfy({ $0 != nil }) {
                var request = make(L("Codex спрашивает"), nil, [open])
                request.steps = steps.compactMap { $0 }
                return request
            }
            let text = questions.compactMap { $0["question"] as? String }.joined(separator: "\n")
            return make(questions.count > 1 ? L("Codex задал %@ вопроса", "\(questions.count)") : L("Codex спрашивает"), text.isEmpty ? nil : text, [open])
        case "mcpServer/elicitation/request":
            let server = params["serverName"] as? String ?? "MCP"
            let message = params["message"] as? String
            // Codex asks to let it use a tool or an app (Computer Use: "Разрешить ChatGPT
            // использовать Safari?"): the same three answers as in Codex.
            if let meta = params["_meta"] as? [String: Any], meta["codex_approval_kind"] as? String == "mcp_tool_call" {
                let persist: [String] = (meta["persist"] as? [String]) ?? (meta["persist"] as? String).map { [$0] } ?? []
                let app = ((meta["tool_params"] as? [String: Any])?["app"] as? String)
                let what = app ?? (meta["tool_title"] as? String) ?? (meta["connector_name"] as? String) ?? (meta["tool_name"] as? String) ?? server
                let risky = (meta["riskLevel"] as? String ?? meta["risk_level"] as? String) == "high" || app != nil
                var choices: [RequestChoice] = [RequestChoice(id: persist.contains("session") ? "elicit:session" : "elicit:accept",
                                                              title: persist.contains("session") ? L("Разрешить в этом разговоре") : L("Разрешить"), role: .allow)]
                if persist.contains("always") { choices.append(RequestChoice(id: "elicit:always", title: L("Всегда разрешать"), role: .allow, extra: true)) }
                choices += [RequestChoice(id: "elicit:decline", title: L("Отклонить"), role: .decline), open]
                return make(app != nil ? L("Codex просит доступ к «%@»", "\(what)") : L("Codex просит разрешение: %@", "\(what)"),
                            [risky ? L("Повышенный риск: агент сможет управлять этим приложением.") : nil, message].compactMap { $0 }.joined(separator: "\n"),
                            choices)
            }
            // A plain confirmation (no form to fill) can be answered here.
            let schema = params["requestedSchema"] as? [String: Any]
            let fields = (schema?["properties"] as? [String: Any])?.isEmpty ?? true
            if fields && params["mode"] as? String != "url" {
                return make(L("%@ просит подтверждения", "\(server)"), message,
                            [RequestChoice(id: "elicit:accept", title: L("Подтвердить"), role: .allow),
                             RequestChoice(id: "elicit:decline", title: L("Отклонить"), role: .decline), open])
            }
            return make(L("%@ просит заполнить данные", "\(server)"), message, [open])
        case "item/tool/call":
            // The app's own pickers (a folder to work in and the like); an orphaned one is not news.
            return nil
        default:
            return make(L("Codex ждёт вашего действия"), nil, [open])
        }
    }

    private static func describe(_ raw: Any?) -> String? {
        guard let profile = raw as? [String: Any] else { return nil }
        var parts: [String] = []
        if JSON.bool((profile["network"] as? [String: Any])?["enabled"]) == true { parts.append(L("доступ в сеть")) }
        if let fs = profile["fileSystem"] as? [String: Any] {
            for path in fs["write"] as? [String] ?? [] { parts.append(L("запись: ") + (path as NSString).abbreviatingWithTildeInPath) }
            for path in fs["read"] as? [String] ?? [] { parts.append(L("чтение: ") + (path as NSString).abbreviatingWithTildeInPath) }
            for entry in fs["entries"] as? [[String: Any]] ?? [] {
                let access = entry["access"] as? String ?? ""
                let pathObject = entry["path"] as? [String: Any]
                let path = pathObject?["path"] as? String ?? pathObject?["pattern"] as? String ?? (pathObject?["value"] as? String) ?? "?"
                parts.append("\(access == "write" ? L("запись") : access == "read" ? L("чтение") : access): \((path as NSString).abbreviatingWithTildeInPath)")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    // MARK: Answering

    /// Sends the pressed answer, after a fresh read shows this very request still waiting with
    /// the same content the card showed.
    static func responder(_ thread: String, _ shown: [String: Any]) -> RequestCenter.Responder {
        { choice in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try send(choice, thread: thread, shown: shown) })
                }
            }
        }
    }

    private static func send(_ choice: RequestChoice, thread: String, shown: [String: Any]) throws {
        try RouteGuard.check(.codex)
        let connection = CodexIPCConnection(timeout: 8)
        try connection.open()
        defer { connection.close() }
        let owner = try connection.discoverOwner(thread)
        let state = try connection.snapshot(thread, owner: owner)
        let current = (state["requests"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        guard let live = current.first(where: { JSON.canonical(["id": $0["id"] ?? NSNull()]) == JSON.canonical(["id": shown["id"] ?? NSNull()]) }),
              JSON.canonical(live) == JSON.canonical(shown) else {
            throw CodexIPCError.app(L("Этот запрос уже закрыт или изменился."))
        }
        let id = shown["id"] ?? NSNull()
        let params = shown["params"] as? [String: Any] ?? [:]
        let method = shown["method"] as? String ?? ""
        var base: [String: Any] = ["conversationId": thread, "requestId": id]
        let command: String
        switch (method, choice.id) {
        case ("item/commandExecution/requestApproval", let decision) where ["accept", "acceptForSession", "decline", "cancel"].contains(decision):
            command = "thread-follower-command-approval-decision"
            base["decision"] = decision
        case ("item/fileChange/requestApproval", let decision) where ["accept", "acceptForSession", "decline", "cancel"].contains(decision):
            command = "thread-follower-file-approval-decision"
            base["decision"] = decision
        case ("item/permissions/requestApproval", "grant"), ("item/permissions/requestApproval", "grantSession"):
            command = "thread-follower-permissions-request-approval-response"
            base["response"] = ["permissions": params["permissions"] ?? [String: Any](), "scope": choice.id == "grant" ? "turn" : "session"]
        case ("item/permissions/requestApproval", "deny"):
            command = "thread-follower-permissions-request-approval-response"
            base["response"] = ["permissions": [String: Any](), "scope": "turn"]
        case ("item/tool/requestUserInput", let option) where option.hasPrefix("option:"):
            guard let index = Int(option.dropFirst("option:".count)),
                  let question = (params["questions"] as? [[String: Any]])?.first, let qid = question["id"] as? String,
                  let options = question["options"] as? [[String: Any]], options.indices.contains(index),
                  let label = options[index]["label"] as? String else { throw CodexIPCError.app(L("Вариант ответа не найден.")) }
            command = "thread-follower-submit-user-input"
            base["response"] = ["answers": [qid: ["answers": [label]]]]
        case ("item/tool/requestUserInput", let picks) where picks.hasPrefix("answers:") || picks.hasPrefix("text:"):
            let picked = RequestAnswer.decode(picks) ?? RequestAnswer(choice: picks).map { [$0] } ?? []
            let questions = params["questions"] as? [[String: Any]] ?? []
            guard !picked.isEmpty, picked.count == questions.count else { throw CodexIPCError.app(L("Ответы не совпадают с вопросами.")) }
            var answers: [String: Any] = [:]
            for (question, answer) in zip(questions, picked) {
                guard let qid = question["id"] as? String else { throw CodexIPCError.app(L("Вариант ответа не найден.")) }
                switch answer {
                case .text(let text):
                    answers[qid] = ["answers": [text]]
                case .option(let index):
                    guard let options = question["options"] as? [[String: Any]], options.indices.contains(index),
                          let label = options[index]["label"] as? String else { throw CodexIPCError.app(L("Вариант ответа не найден.")) }
                    answers[qid] = ["answers": [label]]
                }
            }
            command = "thread-follower-submit-user-input"
            base["response"] = ["answers": answers]
        case ("mcpServer/elicitation/request", let answer) where answer.hasPrefix("elicit:"):
            command = "thread-follower-submit-mcp-server-elicitation-response"
            // As Codex itself answers: accept carries an empty form, decline none; how long a
            // permission lasts goes in _meta.
            switch answer {
            case "elicit:decline": base["response"] = ["action": "decline", "content": NSNull(), "_meta": NSNull()]
            case "elicit:session": base["response"] = ["action": "accept", "content": [String: Any](), "_meta": ["persist": "session"]]
            case "elicit:always": base["response"] = ["action": "accept", "content": [String: Any](), "_meta": ["persist": "always"]]
            default: base["response"] = ["action": "accept", "content": [String: Any](), "_meta": NSNull()]
            }
        default:
            throw CodexIPCError.app(L("Такой ответ здесь не поддерживается."))
        }
        AgentActivity.trace("codex request \(thread): \(command) \(choice.id)")
        try connection.answer(command, params: base, owner: owner)
    }
}
