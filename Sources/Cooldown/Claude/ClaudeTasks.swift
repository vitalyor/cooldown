import Foundation

/// A Claude Code conversation on disk, as the task picker shows it.
struct ClaudeSession: Identifiable, Equatable {
    var id: String          // session id
    var title: String
    var cwd: String
    var transcript: String
    var updated: Date
    var state: ClaudeSessionState
}

enum ClaudeSessionState: Equatable {
    case running
    /// Stopped by a plan limit. `stopID` identifies that exact stop, so it is answered once.
    case limited(stopID: String, at: Date, resetHint: Date?)
    case idle
    case unknown

    var title: String {
        switch self {
        case .running: return L("Задача выполняется")
        case .limited: return L("Остановлена из-за лимита")
        case .idle: return L("Раунд завершён")
        case .unknown: return L("Статус неизвестен")
        }
    }

    var canWatch: Bool {
        switch self {
        case .running, .limited: return true
        default: return false
        }
    }
}

/// One Claude Code conversation that Cooldown continues after the limit resets.
struct ClaudeTask: Codable, Identifiable, Equatable {
    var sessionId: String
    var title: String
    var cwd: String
    var transcript: String
    var maxResumes: Int
    var attempts: Int
    var enabled: Bool
    var status: String
    var reason: String
    var updated: Date
    /// The limit stop already answered with a continuation; never answered twice.
    var answeredStop: String?

    var id: String { sessionId }
}

enum ClaudeTaskError: LocalizedError {
    case notEligible(String)
    case noBinary

    var errorDescription: String? {
        switch self {
        case .notEligible(let reason): return reason
        case .noBinary: return L("Не найдена программа claude. Укажите путь к ней в настройках.")
        }
    }
}

/// Reads Claude Code transcripts to tell whether a conversation is working, finished, or stopped by
/// the plan limit, and continues stopped ones with `claude -p … --resume <session>` once the limit
/// is back. The same rules as Relay for Codex: only chosen conversations, one message per stop, a
/// cap on attempts, nothing approved on the person's behalf.
@MainActor
final class ClaudeTaskManager: ObservableObject {
    @Published private(set) var tasks: [ClaudeTask] = []
    @Published private(set) var sessions: [ClaudeSession] = []
    @Published private(set) var loadingSessions = false

    static let continuation = L("Лимит восстановился. Продолжи прерванную работу в этой сессии. Сначала сверь текущий прогресс и рабочую папку; не повторяй уже выполненные шаги, не расширяй объём работы, не обходи подтверждения. Если работа уже завершена или нужно решение пользователя, прямо скажи об этом и остановись.")

    var onChange: ((ClaudeTask, String) -> Void)?

    private var running: [String: Process] = [:]
    private var lastAdopt = Date.distantPast
    private var adopting = false
    private var storeURL: URL { Settings.appSupport.appendingPathComponent("claude-tasks.json") }
    private var logsURL: URL {
        let url = Settings.appSupport.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Storage

    func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let data = try? Data(contentsOf: storeURL), let saved = try? decoder.decode([ClaudeTask].self, from: data) {
            tasks = saved
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        if let data = try? encoder.encode(tasks) { try? data.write(to: storeURL, options: .atomic) }
    }

    private func update(_ id: String, _ change: (inout ClaudeTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        let before = tasks[index].status
        var task = tasks[index]
        change(&task)
        // The minute's check mostly finds nothing new: no write, no redraw of the panel then.
        guard task != tasks[index] else { return }
        task.updated = Date()
        tasks[index] = task
        save()
        if tasks[index].status != before { onChange?(tasks[index], before) }
    }

    // MARK: Sessions

    func loadSessions() async {
        guard !loadingSessions else { return }
        loadingSessions = true
        defer { loadingSessions = false }
        let root = ClaudePaths.projects
        sessions = await Task.detached(priority: .userInitiated) { Self.discover(root: root) }.value
    }

    /// Sessions changed since `since` (30 days by default). `keep` sees each one's state before its
    /// title is read, so a caller after only some states reads no more than it needs.
    nonisolated static func discover(root: URL, since: Date = Date().addingTimeInterval(-30 * 86400),
                                     keep: (ClaudeSessionState) -> Bool = { _ in true }) -> [ClaudeSession] {
        let fm = FileManager.default
        guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        var result: [ClaudeSession] = []
        let own = ClaudeUsageCLI.transcriptFolder.standardizedFileURL.path
        for project in projects where project.standardizedFileURL.path != own {
            guard let files = try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            // Claude Code names its transcripts by the session's UUID; anything else in there is not
            // one of its sessions (and a name like "--flag" must never reach the command line).
            for file in files where file.pathExtension == "jsonl" && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      modified >= since else { continue }
                let state = state(of: file, modified: modified)
                guard keep(state) else { continue }
                let info = describe(file)
                // Sessions where nothing was ever asked (no prompt, no title) are leftovers such as /usage runs.
                if info.empty { continue }
                result.append(ClaudeSession(id: file.deletingPathExtension().lastPathComponent, title: info.title,
                                            cwd: info.cwd, transcript: file.path, updated: modified, state: state))
            }
        }
        return result.sorted { $0.updated > $1.updated }
    }

    /// Title and folder from the transcript: the custom title if set, else the last prompt.
    nonisolated static func describe(_ file: URL) -> (title: String, cwd: String, empty: Bool) {
        var title: String?
        var prompt: String?
        var cwd: String?
        // From the end, and only lines that carry a wanted key are parsed: the latest of each wins.
        let keys: [(bytes: Data, name: String)] = ["customTitle", "lastPrompt", "cwd"].map { (Data("\"\($0)\"".utf8), $0) }
        for line in rawLines(of: file, tailBytes: 2 << 20).reversed() {
            let wanted = keys.filter { key in
                switch key.name {
                case "customTitle": return title == nil
                case "lastPrompt": return title == nil && prompt == nil
                default: return cwd == nil
                }
            }
            if wanted.isEmpty { break }
            guard wanted.contains(where: { line.range(of: $0.bytes) != nil }),
                  let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            if title == nil, let custom = object["customTitle"] as? String, !custom.isEmpty { title = custom }
            if prompt == nil, let last = object["lastPrompt"] as? String, !last.isEmpty { prompt = last }
            if cwd == nil, let folder = object["cwd"] as? String, !folder.isEmpty { cwd = folder }
        }
        let text = title ?? prompt.map { $0.replacingOccurrences(of: "\n", with: " ") } ?? L("Сессия %@", "\(file.deletingPathExtension().lastPathComponent.prefix(8))")
        return (String(text.prefix(120)), cwd ?? "", title == nil && prompt == nil)
    }

    /// What the end of a transcript says, independent of the clock: kept while the file is unchanged.
    struct Tail: Equatable {
        enum Last: Equatable {
            case none
            /// The turn ended: an answer with end_turn, an interruption, a local command.
            case finished
            /// A request is out or a tool runs: a tool call, its result, a prompt.
            case inFlight
        }
        var last: Last
        var limit: ClaudeSessionState?
    }

    /// A finished-looking session is only let go after this much quiet: a background task's
    /// report can still wake it.
    static let finishedQuiet: TimeInterval = 5 * 60
    /// A tool call left this long without a result is a session closed mid-turn, not work.
    nonisolated static let inFlightQuiet: TimeInterval = 6 * 3600

    nonisolated static func state(of file: URL, modified: Date) -> ClaudeSessionState {
        state(tail(of: file), modified: modified, now: Date())
    }

    nonisolated static func tail(of file: URL) -> Tail {
        // From the end: only the latest prompt or answer matters, so a few lines are parsed, not all.
        for line in rawLines(of: file, tailBytes: 512 << 10).reversed() {
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            if let tail = tail(entry) { return tail }
        }
        return Tail(last: .none)
    }

    /// One transcript entry as the latest of its session; nil for entries that are not a prompt or answer.
    nonisolated static func tail(_ entry: [String: Any]) -> Tail? {
        let type = entry["type"] as? String
        guard type == "assistant" || type == "user", entry["isSidechain"] as? Bool != true else { return nil }
        let message = entry["message"] as? [String: Any]
        if type == "assistant" {
            if let stop = limitStop(entry) { return Tail(last: .finished, limit: stop) }
            let reason = message?["stop_reason"] as? String
            return Tail(last: ["end_turn", "stop_sequence", "refusal"].contains(reason ?? "") ? .finished : .inFlight)
        }
        // A tool's result goes back to the model at once; a prompt starts a request.
        let content = message?["content"]
        if let blocks = content as? [[String: Any]], blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
            return Tail(last: .inFlight)
        }
        let text = (content as? String) ?? (content as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: " ") ?? ""
        // Written by Claude Code itself, not a request: Esc pressed, or a slash command's output.
        let ended = ["[Request interrupted", "<local-command", "<command-name>", "<command-message>"] // l10n:skip
        if entry["isMeta"] as? Bool == true || ended.contains(where: { text.hasPrefix($0) }) { return Tail(last: .finished) }
        return Tail(last: .inFlight)
    }

    nonisolated static func state(_ tail: Tail, modified: Date, now: Date) -> ClaudeSessionState {
        if let limit = tail.limit { return limit }
        if tail.last == .none { return .unknown }
        let quiet = now.timeIntervalSince(modified)
        if quiet < 90 { return .running }
        // A tool still running (a long build, a permission waiting) or a result going back: at work.
        if tail.last == .inFlight && quiet < inFlightQuiet { return .running }
        return .idle
    }

    /// A synthetic assistant message (an API error shown in the conversation) about the plan limit.
    nonisolated static func limitStop(_ entry: [String: Any]) -> ClaudeSessionState? {
        let message = entry["message"] as? [String: Any]
        let synthetic = message?["model"] as? String == "<synthetic>" || entry["isApiErrorMessage"] as? Bool == true || entry["error"] != nil
        guard synthetic else { return nil }
        let content = (message?["content"] as? [[String: Any]]) ?? []
        let text = content.compactMap { $0["text"] as? String }.joined(separator: " ")
        let error = String(describing: entry["error"] ?? "")
        let haystack = (text + " " + error).lowercased()
        let markers = ["rate_limit", "usage limit", "limit reached", "hit your limit", "limit will reset", "resets at", "· resets"]
        guard markers.contains(where: { haystack.contains($0) }) else { return nil }
        let at = Num.date(entry["timestamp"]) ?? Date()
        return .limited(stopID: entry["uuid"] as? String ?? "\(at.timeIntervalSince1970)", at: at, resetHint: resetHint(text, after: at))
    }

    /// "resets 3pm", "resets at 15:30" in the limit message, as the next such moment.
    nonisolated static func resetHint(_ text: String, after: Date) -> Date? {
        let pattern = #"resets?\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let hourRange = Range(match.range(at: 1), in: text), var hour = Int(text[hourRange]) else { return nil }
        let minute = Range(match.range(at: 2), in: text).flatMap { Int(text[$0]) } ?? 0
        if let suffixRange = Range(match.range(at: 3), in: text) {
            let suffix = text[suffixRange].lowercased()
            if suffix == "pm" && hour < 12 { hour += 12 }
            if suffix == "am" && hour == 12 { hour = 0 }
        }
        guard hour < 24, minute < 60 else { return nil }
        let calendar = Calendar.current
        var date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: after) ?? after
        if date <= after { date = calendar.date(byAdding: .day, value: 1, to: date) ?? date }
        return date
    }

    /// The tail's whole lines, unparsed (the first one is cut when the tail starts mid-file).
    nonisolated static func rawLines(of file: URL, tailBytes: Int) -> [Data.SubSequence] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return [] }
        var parts = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        if start > 0, !parts.isEmpty { parts.removeFirst() }
        return parts
    }

    // MARK: Tasks

    func add(_ session: ClaudeSession, maxResumes: Int) throws {
        let fresh = Self.state(of: URL(fileURLWithPath: session.transcript), modified: session.updated)
        guard fresh.canWatch else {
            throw ClaudeTaskError.notEligible(L("Эта сессия сейчас не работает и не остановлена лимитом, продолжать нечего."))
        }
        guard ClaudePaths.binary(override: Settings.claudePath) != nil else { throw ClaudeTaskError.noBinary }
        let attempts = tasks.first { $0.id == session.id }?.attempts ?? 0
        let task = ClaudeTask(sessionId: session.id, title: session.title, cwd: session.cwd, transcript: session.transcript,
                              maxResumes: maxResumes, attempts: attempts, enabled: true,
                              status: fresh == .running ? "watching" : "waiting_quota",
                              reason: fresh == .running ? L("Задача выполняется; если её остановит лимит, Cooldown дождётся сброса.")
                                                        : L("Ждём сброса лимита Claude."),
                              updated: Date(), answeredStop: tasks.first { $0.id == session.id }?.answeredStop)
        tasks.removeAll { $0.id == session.id }
        tasks.insert(task, at: 0)
        save()
    }

    func stop(_ id: String) {
        update(id) {
            $0.enabled = false
            $0.status = "paused"
            $0.reason = L("Вы выключили автопродолжение.")
        }
    }

    /// Sessions stopped by the plan limit are picked up without a separate "add" step. Only ones
    /// that stopped recently and are not already known (including ones the person switched off):
    /// a stopped task stays stopped.
    private func adoptStoppedSessions(now: Date) {
        guard Settings.claudeAutoCode, !adopting, now.timeIntervalSince(lastAdopt) > 5 * 60 else { return }
        lastAdopt = now
        adopting = true
        let root = ClaudePaths.projects
        let known = Set(tasks.map(\.id))
        Task {
            // Only the last day's transcripts, and only stopped ones get their titles read.
            let found = await Task.detached(priority: .utility) {
                Self.discover(root: root, since: now.addingTimeInterval(-24 * 3600)) { state in
                    if case .limited = state { return true }
                    return false
                }
            }.value
            self.adopting = false
            for session in found.prefix(5) where !known.contains(session.id) && !self.tasks.contains(where: { $0.id == session.id }) {
                try? self.add(session, maxResumes: 2)
            }
        }
    }

    /// Called every minute with Claude's current limits.
    func tick(limits: LimitSnapshot?) {
        let now = Date()
        adoptStoppedSessions(now: now)
        let watched = Set(tasks.filter(\.enabled).map(\.transcript))
        tails = tails.filter { watched.contains($0.key) }
        for task in tasks where task.enabled {
            if running[task.id] != nil {
                update(task.id) { $0.status = "resumed"; $0.reason = L("Claude продолжает работу в фоне.") }
                continue
            }
            let file = URL(fileURLWithPath: task.transcript)
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values?.contentModificationDate ?? now
            switch Self.state(tail(of: file, size: values?.fileSize, modified: modified), modified: modified, now: now) {
            case .running:
                update(task.id) { $0.status = "watching"; $0.reason = L("Задача выполняется.") }
            case .unknown:
                // Unreadable for now (being rewritten, moved): nothing is decided on that.
                continue
            case .idle:
                // A finished turn is let go only after a longer quiet: a background task may wake it.
                if now.timeIntervalSince(modified) < Self.finishedQuiet { continue }
                update(task.id) {
                    $0.enabled = false
                    $0.status = "stopped"
                    $0.reason = L("Раунд завершён, продолжать нечего.")
                }
            case .limited(let stopID, let at, let hint):
                if task.answeredStop == stopID {
                    update(task.id) {
                        $0.enabled = false
                        $0.status = "uncertain"
                        $0.reason = L("Продолжение отправлено, но сессия снова на той же остановке. Откройте её и проверьте.")
                    }
                    continue
                }
                if task.attempts >= task.maxResumes {
                    update(task.id) {
                        $0.enabled = false
                        $0.status = "budget"
                        $0.reason = L("Использованы все попытки продолжения.")
                    }
                    continue
                }
                if let wait = waitReason(limits: limits, stoppedAt: at, hint: hint, now: now) {
                    update(task.id) { $0.status = "waiting_quota"; $0.reason = wait }
                    continue
                }
                if now.timeIntervalSince(modified) < 60 {
                    update(task.id) { $0.status = "waiting_quota"; $0.reason = L("Сессию кто-то открыл, подождём минуту.") }
                    continue
                }
                resume(task, stopID: stopID)
            }
        }
    }

    /// Transcript tails by path, with the size and time they were read at: an unchanged file is not read again.
    private var tails: [String: (size: Int?, modified: Date, tail: Tail)] = [:]

    private func tail(of file: URL, size: Int?, modified: Date) -> Tail {
        if let known = tails[file.path], known.size == size, known.modified == modified { return known.tail }
        let tail = Self.tail(of: file)
        tails[file.path] = (size, modified, tail)
        return tail
    }

    /// nil when the limit is back; otherwise why to keep waiting.
    private func waitReason(limits: LimitSnapshot?, stoppedAt: Date, hint: Date?, now: Date) -> String? {
        if let weekly = limits?.weekly, !weekly.isExpired(at: now), weekly.usedPercent >= 99 {
            return L("Исчерпан недельный лимит Claude, ждём сброса %@.", "\(Format.time(weekly.resetsAt, now: now))")
        }
        if let window = limits?.session {
            if window.isExpired(at: now) { return nil }
            if limits.map({ now.timeIntervalSince($0.fetchedAt) < 15 * 60 }) == true && window.usedPercent < 98 { return nil }
            return L("Ждём сброса лимита Claude в %@.", "\(Format.time(window.resetsAt, now: now))")
        }
        if let hint {
            return hint <= now ? nil : L("Ждём сброса лимита Claude в %@.", "\(Format.time(hint, now: now))")
        }
        let fallback = stoppedAt.addingTimeInterval(5 * 3600)
        return fallback <= now ? nil : L("Лимиты Claude не подключены, попробуем в %@.", "\(Format.time(fallback, now: now))")
    }

    private func resume(_ task: ClaudeTask, stopID: String) {
        // Wrong route (VPN down): tried again on a later tick, nothing counted as an attempt.
        guard RouteGuard.allows(.claude) else {
            update(task.id) { $0.reason = L("Жду, пока маршрут к Claude придёт в норму (VPN).") }
            return
        }
        guard let claude = ClaudePaths.binary(override: Settings.claudePath) else {
            update(task.id) { $0.status = "blocked"; $0.reason = ClaudeTaskError.noBinary.localizedDescription }
            return
        }
        // Recorded before starting, so a crash in between can never lead to a second message.
        update(task.id) {
            $0.attempts += 1
            $0.answeredStop = stopID
            $0.status = "resumed"
            $0.reason = L("Лимит восстановился, продолжение отправлено.")
        }
        let process = Process()
        process.executableURL = claude
        guard UUID(uuidString: task.sessionId) != nil else {
            update(task.id) { $0.status = "failed"; $0.reason = L("Неверный идентификатор сессии Claude Code.") }
            return
        }
        process.arguments = ["-p", Self.continuation, "--resume=\(task.sessionId)"]
        if !task.cwd.isEmpty, FileManager.default.fileExists(atPath: task.cwd) {
            process.currentDirectoryURL = URL(fileURLWithPath: task.cwd)
        }
        var environment = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        environment["PATH"] = [claude.deletingLastPathComponent().path, "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                               "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        environment["CLAUDE_CODE_ENABLE_CFC"] = "false" // no look into browsers' folders (macOS 27 blames Cooldown)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let log = logsURL.appendingPathComponent("claude-\(task.sessionId).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try? FileHandle(forWritingTo: log)
        process.standardOutput = handle ?? FileHandle.nullDevice
        process.standardError = handle ?? FileHandle.nullDevice
        let id = task.id
        process.terminationHandler = { finished in
            try? handle?.close()
            let code = finished.terminationStatus
            Task { @MainActor in
                let manager = AppModel.shared.claudeTasks
                manager.running[id] = nil
                if code != 0 {
                    manager.update(id) {
                        $0.status = "blocked"
                        $0.reason = L("Claude завершился с ошибкой (код %@). Подробности в журнале Cooldown.", "\(code)")
                    }
                }
                manager.tick(limits: AppModel.shared.claude.snapshot)
            }
        }
        do {
            try process.run()
            running[id] = process
        } catch {
            update(id) { $0.status = "blocked"; $0.reason = L("Не удалось запустить claude: %@", "\(error.localizedDescription)") }
        }
    }
}
