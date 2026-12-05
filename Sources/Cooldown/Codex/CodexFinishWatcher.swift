import Foundation

/// Notices when any Codex conversation finishes a turn ("task_complete" in its session file)
/// and says so with the agent's last message, like a notch app would. Only conversations the
/// person started (not Codex's own reviewers) and only turns that ran long enough to matter.
@MainActor
final class CodexFinishWatcher {
    static let shared = CodexFinishWatcher()

    private var offsets: [String: UInt64] = [:]
    private var userThreads: [String: Bool] = [:]
    private var threadIds: [String: String] = [:]
    private var titles: [String: String] = [:]
    /// Running token totals per conversation, and the total when the current turn began.
    private var lastTotal: [String: Int] = [:]
    private var turnStart: [String: Int] = [:]
    private let isoDate: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private var timer: Timer?
    private var watch: FolderWatch?
    private var primed = false
    /// Session files the folder watch saw change, and when: wherever they are (a conversation
    /// started days ago keeps writing into that day's folder).
    var touched: [String: Date] = [:]
    /// When each session file was last among the recent ones: what is a day old is forgotten.
    private var lastSeen: [String: Date] = [:]

    func start() {
        // Codex's session folders tell when they change; the timer is only a safety net.
        watch = FolderWatch([CodexPaths.sessions.path, CodexPaths.home.appendingPathComponent("archived_sessions").path], latency: 1.0,
                            changed: { paths in
                                MainActor.assumeIsolated {
                                    let now = Date()
                                    for path in paths where path.hasSuffix(".jsonl") { CodexFinishWatcher.shared.touched[path] = now }
                                }
                            }) {
            // A change: only the files it touched (and the index), no folder listings.
            MainActor.assumeIsolated { CodexFinishWatcher.shared.poll(full: false) }
        }
        timer?.invalidate()
        timer = Timer.every(watch == nil ? 10 : 60) { _ in
            Task { @MainActor in CodexFinishWatcher.shared.poll(full: true) }
        }
        poll(full: true)
    }

    private func poll(full: Bool) {
        guard !AppModel.shared.demoActive else { return }
        let now = Date()
        for file in recentFiles(full: full) {
            let path = file.path
            lastSeen[path] = now
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64) ?? 0
            guard let start = offsets[path] else {
                // First sight (a new conversation, or Codex moved/continued one into a new file):
                // read the tail; turns older than a few minutes are skipped by their timestamps.
                if primed {
                    let tail: UInt64 = 8 << 20
                    let from = Self.lineStart(file, before: size > tail ? size - tail : 0)
                    let used = read(file, from: from, to: size)
                    offsets[path] = from + used
                } else {
                    offsets[path] = size
                    resumeOpenTurn(file, size: size)
                }
                continue
            }
            // The file shrank: Codex rewrote or replaced it. Start over rather than wait forever.
            if size < start {
                AgentActivity.trace("codex session shrank: \(path), reading from the start")
                offsets[path] = 0
                continue
            }
            // A delta can be larger than one read (a long tool output, a big rewrite). Read in
            // chunks and move the offset only over lines that were actually parsed. A partial last
            // line stays for the next look instead of being skipped.
            var cursor = start
            var budget = 64 << 20
            while cursor < size, budget > 0 {
                let used = read(file, from: cursor, to: size)
                guard used > 0 else { break }
                cursor += used
                budget -= Int(min(used, UInt64(budget)))
            }
            offsets[path] = cursor
        }
        primed = true
        if full { forgetOld(before: now.addingTimeInterval(-86400)) }
    }

    /// Drops what is kept about session files not active for a day, so the maps do not grow forever.
    private func forgetOld(before cutoff: Date) {
        for (path, seen) in lastSeen where seen < cutoff {
            let id = threadIds[path] ?? Self.threadId(from: URL(fileURLWithPath: path))
            for key in [id, URL(fileURLWithPath: path).lastPathComponent].compactMap({ $0 }) {
                lastTotal[key] = nil
                turnStart[key] = nil
            }
            if let id { titles[id] = nil }
            offsets[path] = nil
            userThreads[path] = nil
            threadIds[path] = nil
            lastSeen[path] = nil
        }
    }

    /// Session files of conversations active in the last 15 minutes: the ones written to lately,
    /// plus what Codex's own index lists (it knows titles and who started each). Both, because
    /// the index is updated only now and then: a long turn (one started from the Codex app on a
    /// phone, say) drops out of it while it runs, and its end would be noticed only by the timer.
    private func recentFiles(full: Bool) -> [URL] {
        let cutoff = Date().addingTimeInterval(-15 * 60)
        // Listing the folders (archived_sessions can be large) is for the timer only.
        var files = full ? scannedFiles(cutoff: cutoff) : []
        var seen = Set(files.map(\.path))
        touched = touched.filter { $0.value > cutoff }
        for path in touched.keys where seen.insert(path).inserted { files.append(URL(fileURLWithPath: path)) }
        for thread in CodexThreadIndex.updated(since: cutoff) ?? [] where !thread.rolloutPath.isEmpty && thread.rolloutPath.hasSuffix(".jsonl") {
            let url = URL(fileURLWithPath: thread.rolloutPath)
            userThreads[url.path] = thread.isUser
            threadIds[url.path] = thread.id
            if !thread.title.isEmpty { titles[thread.id] = thread.title }
            if seen.insert(url.path).inserted { files.append(url) }
        }
        return files
    }

    private func scannedFiles(cutoff: Date) -> [URL] {
        let fm = FileManager.default
        let calendar = Calendar.current
        var folders: [URL] = [CodexPaths.home.appendingPathComponent("archived_sessions")]
        for day in [Date(), Date().addingTimeInterval(-86400)] {
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            folders.append(CodexPaths.sessions.appendingPathComponent(String(format: "%04d/%02d/%02d", parts.year!, parts.month!, parts.day!)))
        }
        var result: [URL] = []
        for folder in folders {
            guard let names = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for url in names where url.pathExtension == "jsonl" {
                if let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, date > cutoff {
                    result.append(url)
                }
            }
        }
        return result
    }

    /// Cooldown started while a turn was running (or waiting for an answer): the turn's start is in
    /// the file already, so it is picked up from the end of the file. Without it the work would not
    /// show and a question Codex asks would not be followed.
    /// The end of a session file: when its last turn started, if that turn has not ended yet.
    static func openTurnStart(_ text: String, fallback: Date) -> Date? {
        guard let started = text.range(of: "\"task_started\"", options: .backwards)?.lowerBound else { return nil }
        let ended = ["\"task_complete\"", "\"turn_aborted\"", "\"task_aborted\""]
            .compactMap { text.range(of: $0, options: .backwards)?.lowerBound }.max()
        if let ended, ended > started { return nil }
        // The turn's own start time, so the timer on the phone shows how long it has really run.
        let lineStart = text[..<started].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let line = text[lineStart..<started]
        guard let r = line.range(of: "\"timestamp\":\"") else { return fallback }
        let rest = line[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return fallback }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: String(rest[..<end])) ?? fallback
    }

    private func resumeOpenTurn(_ file: URL, size: UInt64) {
        guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              Date().timeIntervalSince(modified) < 6 * 3600,
              let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        let tail: UInt64 = 512 << 10
        try? handle.seek(toOffset: size > tail ? size - tail : 0)
        guard let data = try? handle.readToEnd() else { return }
        let text = String(decoding: data, as: UTF8.self)
        guard Self.openTurnStart(text, fallback: modified) != nil else { return }
        let meta = Self.meta(file)
        // Questions still unanswered in the turn that is still on (the app shows them only then).
        if let id = threadIds[file.path] ?? meta.id ?? Self.threadId(from: file), meta.user {
            let title = titles[id] ?? AppModel.shared.knownTitle(id) ?? Self.indexTitle(id) ?? ""
            let turn = text.range(of: "\"task_started\"", options: .backwards).map { text[$0.lowerBound...] } ?? Substring(text)
            questions(in: Data(turn.utf8), thread: id, title: title, maxAge: 6 * 3600)
        }
        guard Date().timeIntervalSince(modified) < 30 * 60 else { return }
        guard let since = Self.openTurnStart(text, fallback: modified) else { return }
        if userThreads[file.path] == nil {
            userThreads[file.path] = meta.user
            if let id = meta.id { threadIds[file.path] = id }
        }
        guard userThreads[file.path] == true else { return }
        let threadId = threadIds[file.path] ?? Self.threadId(from: file)
        let key = threadId ?? file.lastPathComponent
        let title = threadId.flatMap { titles[$0] ?? AppModel.shared.knownTitle($0) ?? Self.indexTitle($0) } ?? ""
        AgentActivity.trace("codex turn open at start: \(key), since \(since)")
        AgentActivity.shared.started(.codex, key: key, title: title, source: .files, at: since)
    }

    /// Codex's questions with ready answers (asked while it goes on working) and the answers to
    /// them, in one stretch of a session file: what is still unanswered gets a card.
    private func questions(in data: Data, thread: String, title: String, maxAge: TimeInterval) {
        let asks = Data("\"delivery\":\"async\"".utf8), replies = Data("send_user_message_question_reply".utf8)
        let userMessage = Data("\"type\":\"UserMessage\"".utf8)
        guard data.range(of: asks) != nil || data.range(of: replies) != nil || data.range(of: userMessage) != nil else { return }
        var open: [(call: String, questions: [CodexQuestions.Question])] = []
        var answered = Set<String>()
        var spoke = false
        var spokeAt: Date?
        for line in data.split(separator: UInt8(ascii: "\n")) where line.count < 400_000 {
            let raw = Data(line)
            if raw.range(of: asks) != nil, let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
               let date = (object["timestamp"] as? String).flatMap({ isoDate.date(from: $0) }), Date().timeIntervalSince(date) < maxAge,
               let asked = CodexQuestions.asked(in: object) {
                open.append(asked)
            } else if raw.range(of: replies) != nil {
                answered.formUnion(CodexQuestions.answered(in: String(decoding: raw, as: UTF8.self)))
            } else if raw.range(of: userMessage) != nil, raw.prefix(200).range(of: Data("\"event_msg\"".utf8)) != nil {
                // You wrote to the chat yourself: the questions asked before are dealt with there.
                open.removeAll()
                spoke = true
                if let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
                   let date = (object["timestamp"] as? String).flatMap({ isoDate.date(from: $0) }) {
                    spokeAt = max(spokeAt ?? date, date)
                }
            }
        }
        if spoke { CodexQuestions.turnEnded(thread: thread) }
        // An answer still queued from a card is dropped too: the chat went on without it.
        if let spokeAt { CodexQuestions.userWrote(thread: thread, at: spokeAt) }
        for item in open where !answered.contains(item.call) {
            AgentActivity.trace("codex question \(thread.prefix(8)) \(item.call): \(item.questions.count) asked")
            CodexQuestions.show(thread: thread, title: title, call: item.call, questions: item.questions)
        }
        if !answered.isEmpty { CodexQuestions.resolve(thread: thread, calls: Array(answered)) }
    }

    /// How many bytes at the front are whole lines. A partial last line is left for the next look;
    /// an oversized line at a full chunk is skipped. Pure, so `--selftest` can check it.
    nonisolated static func wholeLines(_ data: Data, limit: Int) -> (consumed: Int, oversized: Bool) {
        if data.last == UInt8(ascii: "\n") { return (data.count, false) }
        if let newline = data.lastIndex(of: UInt8(ascii: "\n")) {
            return (data.distance(from: data.startIndex, to: newline) + 1, false)
        }
        if data.count == limit { return (data.count, true) }
        return (0, false)
    }

    /// Reads one chunk of a session file and returns how many bytes it consumed. Only whole lines
    /// are parsed: a line still being written stays in the file for the next poll. A line larger
    /// than the chunk is skipped (its events are not readable anyway) so one huge tool output can
    /// never stop the watcher.
    @discardableResult
    /// The first byte after the newline before `offset`: never start parsing a tail in the middle
    /// of a JSONL line (its event would be lost when the rest arrives).
    private static func lineStart(_ file: URL, before offset: UInt64) -> UInt64 {
        guard offset > 0, let handle = try? FileHandle(forReadingFrom: file) else { return 0 }
        defer { try? handle.close() }
        var end = offset
        while end > 0 {
            let start = end > (64 << 10) ? end - (64 << 10) : 0
            try? handle.seek(toOffset: start)
            guard let data = try? handle.read(upToCount: Int(end - start)), !data.isEmpty else { return 0 }
            if let newline = data.lastIndex(of: 0x0A) { return start + UInt64(newline + 1) }
            end = start
        }
        return 0
    }

    private func read(_ file: URL, from start: UInt64, to end: UInt64) -> UInt64 {
        guard end > start, let handle = try? FileHandle(forReadingFrom: file) else { return 0 }
        defer { try? handle.close() }
        try? handle.seek(toOffset: start)
        let limit = Int(min(end - start, 8 << 20))
        guard let data = try? handle.read(upToCount: limit), !data.isEmpty else {
            AgentActivity.trace("codex session read failed: \(file.lastPathComponent) at \(start)")
            return 0
        }
        let result = Self.wholeLines(data, limit: limit)
        if result.oversized {
            AgentActivity.trace("codex session skipped an oversized line: \(file.lastPathComponent)")
        }
        guard result.consumed > 0 else { return 0 }
        let complete = Data(data.prefix(result.consumed))
        if userThreads[file.path] == nil {
            let meta = Self.meta(file)
            userThreads[file.path] = meta.user
            if let id = meta.id { threadIds[file.path] = id }
        }
        // The conversation's own id is in the first line; the file name can carry a second id
        // (a continued segment), which Codex cannot open.
        let threadId = threadIds[file.path] ?? Self.threadId(from: file)
        guard userThreads[file.path] == true else { return UInt64(result.consumed) }
        let key = threadId ?? file.lastPathComponent
        let title = threadId.flatMap { titles[$0] ?? AppModel.shared.knownTitle($0) ?? Self.indexTitle($0) } ?? ""
        let opener: AgentActivity.Opener = threadId.map { .codexThread($0) } ?? .none
        let activity = AgentActivity.shared
        if let threadId { questions(in: complete, thread: threadId, title: title, maxAge: 30 * 60) }
        for line in complete.split(separator: UInt8(ascii: "\n")) {
            guard let kind = Self.eventKind(line) else { continue }
            if kind == "error" {
                // A failed turn (the usage limit among others): a watched task looks at it now.
                if let threadId { AutoResume.shared.poke(threadId) }
                continue
            }
            if kind == "token_count" {
                activity.touch(.codex, key: key)
                // One parse for both: the running token total and the account limits.
                if let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                   let payload = object["payload"] as? [String: Any] {
                    // A turn already running when Cooldown started: its start is not news, but
                    // the work is (Live Activity, following its questions).
                    if !activity.isActive(.codex, key: key),
                       let date = (object["timestamp"] as? String).flatMap({ isoDate.date(from: $0) }),
                       Date().timeIntervalSince(date) < 60 {
                        activity.started(.codex, key: key, title: title, source: .files, at: date)
                    }
                    if let total = (payload["info"] as? [String: Any])?["total_token_usage"] as? [String: Any] {
                        let sum = (Num.int(total["input_tokens"]) ?? 0) + (Num.int(total["output_tokens"]) ?? 0)
                        if sum > 0 { lastTotal[key] = sum }
                    }
                    if let limits = payload["rate_limits"] as? [String: Any],
                       let date = (object["timestamp"] as? String).flatMap({ isoDate.date(from: $0) }),
                       Date().timeIntervalSince(date) < 5 * 60, let snapshot = Self.limits(limits, at: date) {
                        AppModel.shared.codex.apply(snapshot)
                    }
                }
                continue
            }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let payload = object["payload"] as? [String: Any] else { continue }
            let date = (object["timestamp"] as? String).flatMap { isoDate.date(from: $0) } ?? Date()
            // Codex rewrites whole conversations into new files (continuations, archiving):
            // only what happened in the last few minutes is news.
            guard Date().timeIntervalSince(date) < 5 * 60 else { continue }
            if kind != "started", let threadId { AutoResume.shared.poke(threadId) }
            if kind != "started", let threadId { CodexQuestions.turnEnded(thread: threadId) }
            switch kind {
            case "started":
                turnStart[key] = lastTotal[key]
                activity.started(.codex, key: key, title: title, source: .files, at: date)
            case "aborted":
                activity.ended(.codex, key: key)
            default:
                let duration = (payload["duration_ms"] as? Double).map { $0 / 1000 }
                let message = payload["last_agent_message"] as? String ?? ""
                var tokens: Int?
                if let begin = turnStart.removeValue(forKey: key), let end = lastTotal[key], end > begin { tokens = end - begin }
                activity.finished(.codex, key: key, title: title, message: message, duration: duration,
                                  source: .files, opener: opener, at: date, tokens: tokens)
            }
        }
        return UInt64(result.consumed)
    }

    /// What an event line of a session file is about, from its head alone: complete, started,
    /// aborted, error or token_count; nil for everything else. Only short lines matter; the big
    /// ones (tool output, messages) are skipped unparsed.
    nonisolated static func eventKind(_ line: Data) -> String? {
        guard line.count < 1 << 20 else { return nil }
        // Decoded leniently: a letter cut at the edge of the head must not hide the whole line.
        let text = String(decoding: line.prefix(160), as: UTF8.self)
        guard text.contains("\"event_msg\"") else { return nil }
        if text.contains("\"task_complete\"") { return "complete" }
        if text.contains("\"task_started\"") { return "started" }
        if text.contains("\"turn_aborted\"") || text.contains("\"task_aborted\"") { return "aborted" }
        if text.contains("\"type\":\"error\"") { return "error" }
        if text.contains("\"token_count\"") { return "token_count" }
        return nil
    }

    /// The account limits Codex writes into the session file with each token count.
    static func limits(_ raw: [String: Any], at date: Date) -> LimitSnapshot? {
        if let id = raw["limit_id"] as? String, id != "codex" { return nil }
        var snapshot = LimitSnapshot(provider: .codex, plan: raw["plan_type"] as? String, session: nil, weekly: nil,
                                     fetchedAt: date, source: "Codex")
        for key in ["primary", "secondary"] {
            guard let window = raw[key] as? [String: Any], let used = Num.double(window["used_percent"]),
                  let resets = Num.double(window["resets_at"]) else { continue }
            let minutes = Num.int(window["window_minutes"]) ?? (key == "primary" ? 300 : 10080)
            let limit = LimitWindow(kind: .from(minutes: minutes), usedPercent: min(100, max(0, used)), durationMinutes: minutes,
                                    resetsAt: Date(timeIntervalSince1970: resets))
            if limit.kind == .session { snapshot.session = limit } else { snapshot.weekly = limit }
        }
        return snapshot.session != nil || snapshot.weekly != nil ? snapshot : nil
    }

    /// Names found in session_index.jsonl (nil: none), valid while the file stays as it was.
    private static var indexTitles: [String: String?] = [:]
    private static var indexStamp: [FileAttributeKey: AnyHashable] = [:]

    /// Codex keeps conversation names in session_index.jsonl (one line per rename). The file is
    /// read again only when it changed, not for every event line.
    static func indexTitle(_ id: String) -> String? {
        let url = CodexPaths.home.appendingPathComponent("session_index.jsonl")
        let attributes = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let stamp = attributes.filter { $0.key == .modificationDate || $0.key == .size }.compactMapValues { $0 as? AnyHashable }
        if stamp != indexStamp {
            indexTitles.removeAll()
            indexStamp = stamp
        }
        if let known = indexTitles[id] { return known }
        let name = readIndexTitle(id, url)
        indexTitles[id] = .some(name)
        return name
    }

    private static func readIndexTitle(_ id: String, _ url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var name: String?
        for line in text.split(separator: "\n") where line.contains(id) {
            if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
               (object["id"] as? String)?.lowercased() == id.lowercased(),
               let value = object["thread_name"] as? String, !value.isEmpty {
                name = value
            }
        }
        return name
    }

    static func threadId(from file: URL) -> String? {
        // rollout-2026-10-20T10-42-45-<uuid>.jsonl
        let name = file.deletingPathExtension().lastPathComponent
        guard name.count >= 36 else { return nil }
        let candidate = String(name.suffix(36))
        return UUID(uuidString: candidate) != nil ? candidate.lowercased() : nil
    }

    /// The first line says who started the session (Codex's reviewers and helpers are skipped)
    /// and which conversation it belongs to.
    static func meta(_ file: URL) -> (user: Bool, id: String?) {
        guard let handle = try? FileHandle(forReadingFrom: file), let data = try? handle.read(upToCount: 256 << 10) else { return (false, nil) }
        try? handle.close()
        guard let first = data.split(separator: UInt8(ascii: "\n")).first,
              let object = (try? JSONSerialization.jsonObject(with: Data(first))) as? [String: Any],
              let payload = object["payload"] as? [String: Any] else { return (false, nil) }
        let id = (payload["id"] as? String).flatMap { UUID(uuidString: $0) != nil ? $0.lowercased() : nil }
        if let source = payload["thread_source"] as? String { return (source == "user", id) }
        return (true, id)
    }
}
