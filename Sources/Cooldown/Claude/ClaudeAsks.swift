import AppKit
import Darwin
import Foundation

/// Claude Code's permission requests and questions (terminal, IDE, the Code tab) as cards, and
/// Codex's permission requests (the app, terminal). The permission hook drops each request into a folder and waits; Cooldown answers at once
/// "ask as usual" when you are in the app running that session, and otherwise shows a card and
/// writes back the answer you press. Coming back to that app hands the question back to it.
@MainActor
final class ClaudeAsks {
    static let shared = ClaudeAsks()

    private struct Held {
        var pid: pid_t
        var hostBundle: String?
        var key: String
        var transcript: String?
        var tool: String
        var input: [String: Any]
        /// Where to read the transcript from: a little before its end when the card came up (the call
        /// asked about is just before it), however much the session writes afterwards.
        var from: UInt64
        /// The transcript's size at the last look: unchanged, it is not read again.
        var checked: UInt64 = 0
    }

    private var source: DispatchSourceFileSystemObject?
    private var seen = Set<String>()
    private var held: [String: Held] = [:]
    private var timer: Timer?
    private var observer: NSObjectProtocol?

    func start() {
        let folder = AgentHooks.asks
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        // Leftovers of hooks that are gone (Cooldown was quit while they waited).
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !Self.alive(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { ClaudeAsks.shared.scan() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                                     object: nil, queue: .main) { note in
            let bundle = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated { ClaudeAsks.shared.appActivated(bundle) }
        }
        scan()
    }

    /// The pid at the start of a request file's name: is that hook still waiting?
    private static func alive(_ name: String) -> Bool {
        guard let pid = name.split(separator: "-").first.flatMap({ Int32($0) }) else { return false }
        return kill(pid, 0) == 0
    }

    private func path(_ id: String, _ ext: String) -> URL { AgentHooks.asks.appendingPathComponent("\(id).\(ext)") }

    private func scan() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: AgentHooks.asks.path)) ?? []
        let requests = Set(names.filter { $0.hasSuffix(".req") }.map { String($0.dropLast(4)) })
        for id in requests where !seen.contains(id) {
            seen.insert(id)
            let ack = path(id, "ack")
            FileManager.default.createFile(atPath: ack.path, contents: Data())
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ack.path)
            handle(id)
        }
        // Answered here, or the hook gave up / was stopped.
        for id in seen where !requests.contains(id) {
            seen.remove(id)
            if let entry = held.removeValue(forKey: id) { RequestCenter.shared.resolved(entry.key) }
        }
    }

    private func handle(_ id: String) {
        guard let data = try? Data(contentsOf: path(id, "req")),
              let input = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pid = id.split(separator: "-").first.flatMap({ Int32($0) }) else { pass(id); return }
        let codex = Self.isCodex(id)
        // An older Codex app shows its requests through its socket, and "approve for me" leaves the
        // decision to Codex's own reviewer, which must not wait for this hook.
        if codex, CodexRequestWatcher.shared.live || Self.reviewerDecides(input["transcript_path"] as? String) { pass(id); return }
        let host = Self.hostApp(of: pid)
        // In the very app that runs this session, with someone at the keyboard: ask as usual there.
        if let host, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == host, ToastController.idleSeconds < 120 {
            pass(id)
            return
        }
        // Another tool (Coucou/NotchBuddy) also answers permission requests. While it runs and the
        // person is at this Mac, leave the question to it rather than showing a second card; when they
        // are away or the screen is locked, Cooldown takes it so the phone still gets an answer.
        if !ToastController.screenLocked, ToastController.idleSeconds < 120, AgentHooks.foreignPermissionAnswers(codex ? .codex : .claude) {
            AgentActivity.trace("ask \(id): left to another permission handler")
            pass(id)
            return
        }
        guard Settings.notifyAttention, let request = codex ? Self.codexCard(input, id: id) : card(input, id: id, host: host) else { pass(id); return }
        // Codex asks nowhere else while the hook waits: nothing to look for in its file.
        let transcript = codex ? nil : input["transcript_path"] as? String
        let size = transcript.flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? UInt64 } ?? 0
        held[id] = Held(pid: pid, hostBundle: host, key: request.key, transcript: transcript,
                        tool: input["tool_name"] as? String ?? "", input: input["tool_input"] as? [String: Any] ?? [:],
                        from: size > 256 * 1024 ? size - 256 * 1024 : 0)
        AgentActivity.trace("claude ask \(id) held (\(input["tool_name"] as? String ?? "?"), host \(host ?? "?"))")
        RequestCenter.shared.post(request, open: { [weak self] in self?.handBack(id, activate: true) },
                                  respond: { [weak self] choice in try await self?.respond(id, input: input, choice: choice) })
        if timer == nil {
            timer = Timer.every(3) { _ in Task { @MainActor in ClaudeAsks.shared.checkAlive() } }
        }
    }

    private func checkAlive() {
        for (id, entry) in held where kill(entry.pid, 0) != 0 {
            held[id] = nil
            RequestCenter.shared.resolved(entry.key)
            try? FileManager.default.removeItem(at: path(id, "req"))
            try? FileManager.default.removeItem(at: path(id, "ack"))
        }
        // Answered in Claude's own window: the Code tab asks there at the same time and does not stop
        // the hook, which would keep the card up for an hour. The transcript then holds the result of
        // the very call asked about; the hook is let go with "ask as usual" (Claude no longer listens).
        for (id, entry) in held {
            guard let transcript = entry.transcript,
                  let size = (try? FileManager.default.attributesOfItem(atPath: transcript))?[.size] as? UInt64,
                  size != entry.checked else { continue }
            held[id]?.checked = size
            guard let tail = Self.read(transcript, from: entry.from),
                  Self.answered(tail, tool: entry.tool, input: entry.input) else { continue }
            held[id] = nil
            RequestCenter.shared.resolved(entry.key)
            pass(id)
            AgentActivity.trace("claude ask \(id): answered in Claude itself")
        }
        if held.isEmpty { timer?.invalidate(); timer = nil }
    }

    private static func read(_ path: String, from offset: UInt64) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        // ponytail: reads all that was written since the card came up, every 3 s; fine for the minutes a
        // card stays (an hour at most), remember the scanned end if a busy session makes this slow.
        handle.seek(toFileOffset: offset)
        return String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
    }

    /// Whether the last call of `tool` with this input already has its result in the transcript.
    /// Claude's app adds service fields of its own to the input it asks about ("_approval"): left out.
    nonisolated static func answered(_ transcript: String, tool: String, input: [String: Any]) -> Bool {
        func plain(_ input: [String: Any]) -> NSDictionary { input.filter { !$0.key.hasPrefix("_") } as NSDictionary }
        let input = plain(input)
        var call: String?
        var results = Set<String>()
        for line in transcript.split(separator: "\n") {
            guard line.contains("tool_"), let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let content = (entry["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for block in content {
                if block["type"] as? String == "tool_use", block["name"] as? String == tool, let id = block["id"] as? String,
                   plain(block["input"] as? [String: Any] ?? [:]) == input { call = id }
                if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String { results.insert(id) }
            }
        }
        return call.map(results.contains) ?? false
    }

    /// Back in the app running the session: the question goes back to it, as usual.
    private func appActivated(_ bundle: String?) {
        guard let bundle else { return }
        for (id, entry) in held where entry.hostBundle == bundle { handBack(id, activate: false) }
    }

    private func handBack(_ id: String, activate: Bool) {
        guard let entry = held.removeValue(forKey: id) else { return }
        RequestCenter.shared.resolved(entry.key)
        pass(id)
        if activate, let bundle = entry.hostBundle,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first {
            app.activate()
        }
    }

    /// "Ask as usual": an empty answer.
    private func pass(_ id: String) {
        do { try write(id, Data()) }
        catch { AgentActivity.trace("claude ask \(id): could not hand back request: \(error.localizedDescription)") }
    }

    private func write(_ id: String, _ data: Data) throws {
        try Self.writeResponse(data, to: path(id, "res"))
    }

    static func writeResponse(_ data: Data, to response: URL) throws {
        let temp = response.appendingPathExtension(UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        try data.write(to: temp)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        try FileManager.default.moveItem(at: temp, to: response)
    }

    private func respond(_ id: String, input: [String: Any], choice: RequestChoice) async throws {
        guard let entry = held[id], kill(entry.pid, 0) == 0,
              FileManager.default.fileExists(atPath: path(id, "req").path) else {
            throw ResumeError.refused(Self.isCodex(id) ? L("Этот запрос уже закрыт или изменился.") : L("Claude Code уже не ждёт этого ответа."))
        }
        if Self.isCodex(id) {
            try RouteGuard.check(.codex)
            guard let answer = Self.codexAnswer(choice.id) else { throw ResumeError.refused(L("Такой ответ здесь не поддерживается.")) }
            try write(id, JSONSerialization.data(withJSONObject: answer))
            held[id] = nil
            AgentActivity.trace("codex ask \(id): \(choice.id)")
            return
        }
        let tool = input["tool_name"] as? String ?? ""
        let toolInput = input["tool_input"] as? [String: Any] ?? [:]
        var decision: [String: Any]
        switch choice.id {
        case "allow":
            decision = ["behavior": "allow", "updatedInput": toolInput]
        case "allowSession":
            let suggestions = (input["permission_suggestions"] as? [[String: Any]] ?? []).filter { $0["destination"] as? String == "session" }
            decision = ["behavior": "allow", "updatedInput": toolInput, "updatedPermissions": suggestions]
        case "deny":
            decision = ["behavior": "deny", "message": L("Пользователь отклонил это действие (из Cooldown).")]
        case let option where option.hasPrefix("option:") && tool == "AskUserQuestion":
            guard let index = Int(option.dropFirst("option:".count)),
                  let question = (toolInput["questions"] as? [[String: Any]])?.first, let text = question["question"] as? String,
                  let options = question["options"] as? [[String: Any]], options.indices.contains(index),
                  let label = options[index]["label"] as? String else { throw ResumeError.refused(L("Вариант ответа не найден.")) }
            decision = ["behavior": "allow", "updatedInput": ["questions": toolInput["questions"] ?? [Any](), "answers": [text: label]]]
        case let picks where picks.hasPrefix("answers:") && tool == "AskUserQuestion":
            let questions = toolInput["questions"] as? [[String: Any]] ?? []
            guard let choices = RequestAnswer.decode(picks), choices.count == questions.count else {
                throw ResumeError.refused(L("Ответы не совпадают с вопросами."))
            }
            var answers: [String: String] = [:]
            for (question, answer) in zip(questions, choices) {
                guard let text = question["question"] as? String else { throw ResumeError.refused(L("Вопрос не найден.")) }
                switch answer {
                case .option(let index):
                    guard let options = question["options"] as? [[String: Any]],
                          options.indices.contains(index), let label = options[index]["label"] as? String else {
                        throw ResumeError.refused(L("Вариант ответа не найден."))
                    }
                    answers[text] = label
                case .text(let typed):
                    let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { throw ResumeError.refused(L("Пустой ответ.")) }
                    answers[text] = trimmed
                }
            }
            decision = ["behavior": "allow", "updatedInput": ["questions": toolInput["questions"] ?? [Any](), "answers": answers]]
        default:
            throw ResumeError.refused(L("Такой ответ здесь не поддерживается."))
        }
        let output: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        let data = try JSONSerialization.data(withJSONObject: output)
        try write(id, data)
        held[id] = nil
        AgentActivity.trace("claude ask \(id): answered")
    }

    // MARK: Codex

    nonisolated private static func isCodex(_ id: String) -> Bool { id.hasSuffix("-codex") }

    /// Codex takes "allow" or "deny" and refuses anything more (changed input, a rule for the session).
    nonisolated static func codexAnswer(_ choice: String) -> [String: Any]? {
        let decision: [String: Any]
        switch choice {
        case "allow": decision = ["behavior": "allow"]
        case "deny": decision = ["behavior": "deny", "message": L("Пользователь отклонил это действие (из Cooldown).")]
        default: return nil
        }
        return ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
    }

    /// Who decides in this turn, from the session file's last turn settings.
    nonisolated static func reviewerDecides(_ path: String?) -> Bool {
        guard let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
              let mark = data.range(of: Data(#""approvals_reviewer":""#.utf8), options: .backwards) else { return false }
        return !data[mark.upperBound...].starts(with: Data(#"user""#.utf8))
    }

    nonisolated static func codexCard(_ input: [String: Any], id: String) -> AgentRequest? {
        guard let thread = input["session_id"] as? String, !thread.isEmpty else { return nil }
        let tool = input["tool_name"] as? String ?? ""
        let toolInput = input["tool_input"] as? [String: Any] ?? [:]
        let headline: String, detail: String?
        switch tool {
        case "Bash":
            headline = L("Codex хочет выполнить команду")
            detail = [toolInput["command"] as? String, toolInput["description"] as? String].compactMap { $0 }.joined(separator: "\n")
        case "apply_patch", "Edit", "Write":
            headline = L("Codex хочет изменить файлы")
            let patch = toolInput["command"] as? String ?? toolInput["input"] as? String
            let files = patch.map(Self.patchedFiles) ?? []
            detail = files.isEmpty ? patch : files.joined(separator: "\n")
        default:
            headline = L("Codex просит разрешение: %@", tool)
            detail = toolInput.isEmpty ? nil : (try? JSONSerialization.data(withJSONObject: toolInput, options: [.sortedKeys, .withoutEscapingSlashes]))
                .flatMap { String(data: $0, encoding: .utf8) }
        }
        let title = CodexThreadIndex.thread(id: thread)?.title ?? L("Диалог Codex")
        // Nothing to show of what is asked: it is not allowed from here.
        let allow = detail?.isEmpty == false ? [RequestChoice(id: "allow", title: L("Разрешить"), role: .allow)] : []
        return AgentRequest(key: CodexRequestWatcher.prefix(thread) + "hook-" + id, provider: .codex, chat: "«\(title)»",
                            headline: headline, detail: detail,
                            choices: allow + [RequestChoice(id: "deny", title: L("Отклонить"), role: .decline),
                                              RequestChoice(id: "open", title: L("Ответить там"), role: .open)],
                            appBundleIDs: [], threadId: thread)
    }

    /// The files a patch touches, one per line of its own headers.
    nonisolated static func patchedFiles(_ patch: String) -> [String] {
        patch.split(separator: "\n").compactMap { line in
            ["*** Update File: ", "*** Add File: ", "*** Delete File: ", "*** Move to: "].first(where: line.hasPrefix).map {
                let mark = $0.hasPrefix("*** Add") ? "+ " : $0.hasPrefix("*** Delete") ? "− " : $0.hasPrefix("*** Move") ? "→ " : ""
                return mark + (String(line.dropFirst($0.count)) as NSString).abbreviatingWithTildeInPath
            }
        }
    }

    // MARK: What the card says

    private func card(_ input: [String: Any], id: String, host: String?) -> AgentRequest? {
        let tool = input["tool_name"] as? String ?? ""
        let toolInput = input["tool_input"] as? [String: Any] ?? [:]
        let project = (input["cwd"] as? String).map { Stats.projectName($0) } ?? ""
        let chat = project.isEmpty ? "Claude Code" : "Claude Code · \(project)"
        let open = RequestChoice(id: "open", title: L("Ответить там"), role: .open)
        let hasSession = (input["permission_suggestions"] as? [[String: Any]] ?? []).contains { $0["destination"] as? String == "session" }
        var approve = [RequestChoice(id: "allow", title: L("Разрешить"), role: .allow)]
        if hasSession { approve.append(RequestChoice(id: "allowSession", title: L("На всю сессию"), role: .allow)) }
        approve += [RequestChoice(id: "deny", title: L("Отклонить"), role: .decline), open]
        func make(_ headline: String, _ detail: String?, _ choices: [RequestChoice]) -> AgentRequest {
            AgentRequest(key: "claude-code|\(id)", provider: .claude, chat: chat, headline: headline, detail: detail,
                         choices: choices, appBundleIDs: [], threadId: nil)
        }
        func home(_ path: String?) -> String? { path.map { ($0 as NSString).abbreviatingWithTildeInPath } }
        switch tool {
        case "Bash":
            let text = [toolInput["command"] as? String, toolInput["description"] as? String].compactMap { $0 }.joined(separator: "\n")
            return make(L("Claude хочет выполнить команду"), text, approve)
        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            return make(tool == "Write" ? L("Claude хочет создать или перезаписать файл") : L("Claude хочет изменить файл"),
                        home(toolInput["file_path"] as? String ?? toolInput["notebook_path"] as? String), approve)
        case "WebFetch":
            return make(L("Claude хочет открыть страницу"), toolInput["url"] as? String, approve)
        case "WebSearch":
            return make(L("Claude хочет поискать в интернете"), toolInput["query"] as? String, approve)
        case "ExitPlanMode":
            let plan = (toolInput["plan"] as? String).map { String($0.prefix(600)) }
            return make(L("Claude предлагает план"), plan,
                        [RequestChoice(id: "allow", title: L("Одобрить"), role: .allow),
                         RequestChoice(id: "deny", title: L("Отклонить"), role: .decline), open])
        case "AskUserQuestion":
            let questions = toolInput["questions"] as? [[String: Any]] ?? []
            if questions.count == 1, let question = questions.first, JSON.bool(question["multiSelect"]) != true,
               let options = question["options"] as? [[String: Any]], !options.isEmpty {
                var choices = options.enumerated().compactMap { index, option -> RequestChoice? in
                    guard let label = option["label"] as? String else { return nil }
                    let note = (option["description"] as? String).flatMap { $0.isEmpty ? nil : " — " + $0 } ?? ""
                    return RequestChoice(id: "option:\(index)", title: label + note)
                }
                choices.append(RequestChoice(id: "open", title: L("Свой ответ там"), role: .open))
                return make(L("Claude спрашивает"), question["question"] as? String, choices)
            }
            let steps = questions.map { question -> RequestStep? in
                guard JSON.bool(question["multiSelect"]) != true, let options = question["options"] as? [[String: Any]], !options.isEmpty else { return nil }
                var choices = options.enumerated().compactMap { index, option -> RequestChoice? in
                    guard let label = option["label"] as? String else { return nil }
                    let note = (option["description"] as? String).flatMap { $0.isEmpty ? nil : " — " + $0 } ?? ""
                    return RequestChoice(id: "option:\(index)", title: label + note)
                }
                choices.append(RequestChoice(id: "open", title: L("Ответить там"), role: .open))
                return RequestStep(headline: L("Claude спрашивает"), detail: question["question"] as? String, choices: choices)
            }
            if questions.count > 1, steps.allSatisfy({ $0 != nil }) {
                var request = make(L("Claude спрашивает"), nil, [open])
                request.steps = steps.compactMap { $0 }
                return request
            }
            let text = questions.compactMap { $0["question"] as? String }.joined(separator: "\n")
            return make(questions.count > 1 ? L("Claude задал %@ вопроса", "\(questions.count)") : L("Claude спрашивает"), text, [open])
        default:
            if tool.hasPrefix("mcp__") {
                let parts = tool.split(separator: "_", omittingEmptySubsequences: true)
                let server = parts.count > 1 ? String(parts[1]) : "MCP"
                let name = parts.count > 2 ? parts[2...].joined(separator: "_") : tool
                return make(L("Claude хочет использовать %@", "\(server)"), name, approve)
            }
            return make(L("Claude просит разрешение: %@", "\(tool)"), nil, approve)
        }
    }

    // MARK: Which app runs the session

    /// Walks up from the hook's process to the first one that is an app (Terminal, iTerm,
    /// VS Code, Claude…): that is where the person would answer.
    static func hostApp(of pid: pid_t) -> String? {
        var current = pid
        for _ in 0..<30 {
            if let app = NSRunningApplication(processIdentifier: current), let bundle = app.bundleIdentifier,
               app.activationPolicy == .regular {
                return bundle
            }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, current]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
            let parent = info.kp_eproc.e_ppid
            if parent <= 1 || parent == current { return nil }
            current = parent
        }
        return nil
    }
}
