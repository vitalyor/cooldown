import Darwin
import Foundation

/// Claude Code keeps a session's context cached for an hour after its latest request (on a plan
/// within its limits; five minutes with an API key). After that, the next message reads the whole
/// context again at the price of writing it to the cache: for a big session, dozens of times what
/// a short message costs, out of the same limits. Whether that is worth avoiding depends on one
/// thing only the person knows: will they come back to this session soon. So Cooldown asks.
///
/// A quarter of an hour before a big, idle session goes cold, a card says when, and offers
/// "Продлить": Cooldown's Stop hook (see `AgentHooks.keepText`) wakes that session once, the model
/// answers "ok" from the cache, and the cache lives another hour. Nothing is sent without the press.
@MainActor
final class ClaudeCacheWatch {
    static let shared = ClaudeCacheWatch()

    /// What a session's transcript says about its cache after the latest request.
    struct Cache: Equatable {
        var context: Int          // tokens the next request would read (or write again)
        var ttl: TimeInterval     // 3600 or 300
        var sent: Date            // when the latest request went out: the cache counts from there
        var read: Int             // of the latest answer: tokens read from the cache
        var written: Int          // and written to it
        /// The latest prompt, request or answer of the main thread: a later one means the session
        /// is working again.
        var last: Date = .distantPast
        var expires: Date { sent.addingTimeInterval(ttl) }
    }

    private struct Session {
        var title: String
        var transcript: String
        var idle: Bool
        var cache: Cache?
    }

    /// Only a session this big is worth a card: below it the rebuild costs little.
    static let minContext = 50_000
    static let warnBefore: TimeInterval = 15 * 60

    private var sessions: [String: Session] = [:]
    /// The request a card was already shown for (or turned down): one card per idle stretch.
    private var asked: [String: Date] = [:]
    /// "Продлить" pressed: the turn it causes is Cooldown's, not the person's.
    private var wakes: [String: Date] = [:]
    private var timer: Timer?

    static func cardKey(_ session: String) -> String { "cache-" + session }

    // MARK: From Claude Code's hooks

    /// `tail`: the transcript's last bytes when the caller already has them (up to `tailBytes`;
    /// a tail that long starts mid-line); nil reads the file.
    func stopped(_ id: String, title: String, transcript: String?, at time: Date, tail: Data? = nil) {
        guard let transcript, !transcript.isEmpty else { return }
        var session = sessions[id] ?? Session(title: title, transcript: transcript, idle: true)
        session.title = title
        session.transcript = transcript
        session.idle = true
        // Read off the main thread (up to half a megabyte of JSON); no card from the old reading meanwhile.
        session.cache = nil
        sessions[id] = session
        var woken = false
        if let pressed = wakes[id], time.timeIntervalSince(pressed) < Self.wakeWindow {
            wakes[id] = nil
            woken = true
        }
        reads[id, default: 0] += 1
        let generation = reads[id]
        let url = URL(fileURLWithPath: transcript)
        Task { @MainActor in
            let cache = await Task.detached(priority: .utility) { tail.map { Self.read(tail: $0) } ?? Self.read(url) }.value
            // A later stop started a newer read: that one counts.
            guard self.reads[id] == generation, self.sessions[id]?.transcript == transcript else { return }
            self.sessions[id]?.cache = cache
            if woken, let cache { self.checkWake(id, cache) }
            self.start()
            self.tick()
        }
    }

    /// Reads of a session's transcript started by its stops; only the newest one's result is used.
    private var reads: [String: Int] = [:]

    /// The person wrote in the session: it is warm again, and the card is out of date. A press
    /// of "Продлить" not taken yet is dropped: a wake now would land in the person's own turn.
    func prompted(_ id: String) {
        sessions[id]?.idle = false
        ToastController.shared.dismiss(key: Self.cardKey(id))
        if wakes[id] != nil {
            wakes[id] = nil
            try? FileManager.default.removeItem(at: AgentHooks.keepDir.appendingPathComponent("\(id).go"))
            AgentActivity.trace("cache: \(id) prompted, pending keep-warm dropped")
        }
    }

    /// The prompt a "Продлить" wake starts the turn with: the hook's own words, so a prompt the
    /// person typed while a press was pending is told apart from Cooldown's wake.
    nonisolated static func isWakePrompt(_ prompt: String?) -> Bool {
        prompt?.contains(AgentHooks.keepMessage) == true
    }

    func ended(_ id: String) {
        sessions[id] = nil
        asked[id] = nil
        reads[id] = nil
        ToastController.shared.dismiss(key: Self.cardKey(id))
    }

    /// The turn that just ended or started was woken by "Продлить": no "Claude finished" for it.
    func isOwnWake(_ id: String) -> Bool {
        wakes[id].map { Date().timeIntervalSince($0) < Self.wakeWindow } ?? false
    }

    /// How long a press waits for its turn to end: an "ok" over a big context can take minutes
    /// when the service is busy.
    static let wakeWindow: TimeInterval = 600

    /// The turn "Продлить" woke failed (a limit, an API error): said once, as Cooldown's own.
    func wakeFailed(_ id: String, reason: String) {
        wakes[id] = nil
        AgentActivity.trace("cache: \(id) wake failed — \(reason)")
        ToastController.shared.show(ToastContent(key: "cache-miss-\(id)", kind: .warning, provider: .claude,
                                                 title: L("Не удалось продлить"),
                                                 body: reason.isEmpty ? L("Сессия ответила ошибкой. Если она ещё нужна, напишите в неё что-нибудь — кэш проживёт ещё час.") : reason,
                                                 life: .auto(20)))
    }

    /// Still idle: no prompt, request or answer since the turn ended (a turn can start without a
    /// prompt event Cooldown saw: a pasted prompt too big for the hook, a background task).
    private func stillIdle(_ id: String) -> Bool {
        guard var session = sessions[id], session.idle else { return false }
        guard let now = Self.read(URL(fileURLWithPath: session.transcript)), let then = session.cache,
              now.last > then.last else { return true }
        session.idle = false
        sessions[id] = session
        return false
    }

    // MARK: The card

    private func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            MainActor.assumeIsolated { ClaudeCacheWatch.shared.tick() }
        }
    }

    func tick(now: Date = Date()) {
        for (id, session) in sessions {
            guard let cache = session.cache else { continue }
            let key = Self.cardKey(id)
            // Gone cold, or a session left for good: its card goes, and it is forgotten.
            if now >= cache.expires {
                ToastController.shared.dismiss(key: key)
                if now.timeIntervalSince(cache.expires) > 6 * 3600 { sessions[id] = nil; asked[id] = nil }
                continue
            }
            guard Settings.cacheWarn, session.idle, Self.worthAsking(cache), asked[id] != cache.sent,
                  now >= cache.expires.addingTimeInterval(-Self.warnBefore) else { continue }
            asked[id] = cache.sent
            // Still idle? The transcript is read off the main thread; the card follows if so.
            let url = URL(fileURLWithPath: session.transcript)
            Task { @MainActor in
                let latest = await Task.detached(priority: .utility) { Self.read(url) }.value
                guard let current = self.sessions[id], current.idle, current.cache == cache else { return }
                if let latest, latest.last > cache.last {
                    self.sessions[id]?.idle = false
                    return
                }
                ToastController.shared.show(Self.card(id: id, title: current.title, cache: cache, canExtend: Self.waiting(id)))
            }
        }
    }

    /// A one-hour cache of a big context. Five minutes leave no time for a card.
    static func worthAsking(_ cache: Cache) -> Bool { cache.ttl >= 3000 && cache.context >= minContext }

    static func card(id: String, title: String, cache: Cache, canExtend: Bool) -> ToastContent {
        let size = "\(max(1, cache.context / 1000))"
        let clock = Format.clock(cache.expires)
        var body = L("Контекст — %@ тыс. токенов. Если вернётесь к сессии после %@, Claude прочитает его заново целиком, а это в десятки раз дороже короткого сообщения.", size, clock)
        body += "\n" + (canExtend ? L("«Продлить» отправит в сессию одно короткое «ok»: кэш проживёт ещё час.")
                                  : L("Чтобы продлить, напишите в сессию что-нибудь до %@.", clock))
        return ToastContent(key: cardKey(id), kind: .info, provider: .claude,
                            title: L("«%@»: кэш остынет в %@", title, clock), body: body,
                            actions: canExtend ? [.keepWarm(id), .letCool(id)] : [.letCool(id)], life: .sticky)
    }

    // MARK: The buttons

    /// "Продлить": the session's waiting hook wakes it. False when no hook waits there (a session
    /// started before the hook was installed, or one that is closed).
    @discardableResult
    func extend(_ id: String) -> Bool {
        ToastController.shared.dismiss(key: Self.cardKey(id))
        // Working again since the card: its cache is in use, and a wake would land mid-turn.
        guard stillIdle(id) else {
            AgentActivity.trace("cache: \(id) is working again; nothing sent")
            return true
        }
        guard Self.waiting(id) else { return false }
        let go = AgentHooks.keepDir.appendingPathComponent("\(id).go")
        guard FileManager.default.createFile(atPath: go.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return false }
        let pressed = Date()
        wakes[id] = pressed
        AgentActivity.trace("cache: keep \(id) warm (\(sessions[id]?.cache.map { "\($0.context / 1000)k" } ?? "?"))")
        // The hook takes the press within seconds. If it did not (the session is gone), the press
        // is not left looking done. Taken, the turn itself may take minutes: it is waited for.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(90))
            guard let self, self.wakes[id] == pressed else { return }
            guard FileManager.default.fileExists(atPath: go.path) else { return }
            self.wakes[id] = nil
            try? FileManager.default.removeItem(at: go)
            AgentActivity.trace("cache: \(id) did not wake")
            ToastController.shared.show(ToastContent(key: "cache-miss-\(id)", kind: .warning, provider: .claude,
                                                     title: L("Не удалось продлить"),
                                                     body: L("Сессия не ответила. Если она ещё нужна, напишите в неё что-нибудь — кэш проживёт ещё час."),
                                                     life: .auto(20)))
        }
        return true
    }

    func letCool(_ id: String) {
        ToastController.shared.dismiss(key: Self.cardKey(id))
        if let sent = sessions[id]?.cache?.sent { asked[id] = sent }
    }

    /// The answer to "Продлить" should have read nearly all of the context from the cache. If it
    /// wrote most of it again, the extension missed: said once, so it is not pressed in vain again.
    private func checkWake(_ id: String, _ cache: Cache) {
        let total = cache.read + cache.written
        let share = total > 0 ? Double(cache.read) / Double(total) : 0
        AgentActivity.trace("cache: \(id) kept warm — read \(cache.read), wrote \(cache.written)")
        guard share < 0.8 else { return }
        ToastController.shared.show(ToastContent(key: "cache-miss-\(id)", kind: .warning, provider: .claude,
                                                 title: L("Продление не попало в кэш"),
                                                 body: L("Claude прочитал контекст заново (%@ тыс. токенов). Такое бывает после обновления Claude Code или смены модели.", "\(max(1, cache.written / 1000))"),
                                                 life: .auto(20)))
    }

    /// A hook of this session waits for "Продлить" right now.
    static func waiting(_ id: String) -> Bool {
        let file = AgentHooks.keepDir.appendingPathComponent("\(id).pid")
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return false }
        return kill(pid, 0) == 0
    }

    // MARK: Reading a transcript

    /// The latest main-thread answer's usage and when its request went out (the entry before it).
    nonisolated static func read(_ url: URL) -> Cache? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        return read(tail: data, cut: start > 0)
    }

    nonisolated static let tailBytes = 512_000

    /// A transcript's last bytes. `cut` (by default: as long as a tail is read) means it starts mid-file.
    nonisolated static func read(tail: Data, cut: Bool? = nil) -> Cache? {
        var data = tail[...]
        // Started mid-file: the first line is cut, possibly inside a multi-byte letter (which would
        // make the whole tail undecodable). It starts after the first newline.
        if cut ?? (tail.count >= tailBytes), let newline = data.firstIndex(of: 0x0A) { data = data[data.index(after: newline)...] }
        return parse(String(decoding: data, as: UTF8.self))
    }

    nonisolated static func parse(_ text: String) -> Cache? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func date(_ value: Any?) -> Date? {
            guard let string = value as? String else { return nil }
            return iso.date(from: string) ?? ISO8601DateFormatter().date(from: string)
        }
        var before: Date?
        var found: Cache?
        var lastMessage: String?
        var ttl: TimeInterval?
        var last = Date.distantPast
        for line in text.split(separator: "\n") {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  object["isSidechain"] as? Bool != true else { continue }
            let time = date(object["timestamp"])
            let type = object["type"] as? String
            if let time, ["user", "assistant", "api-request"].contains(type ?? "") { last = max(last, time) }
            if type == "assistant", let message = object["message"] as? [String: Any],
               // An error Claude Code wrote itself, not an answer: nothing was read or cached.
               message["model"] as? String != "<synthetic>",
               let usage = message["usage"] as? [String: Any], let time {
                let input = Num.int(usage["input_tokens"]) ?? 0
                let read = Num.int(usage["cache_read_input_tokens"]) ?? 0
                let written = Num.int(usage["cache_creation_input_tokens"]) ?? 0
                // The kind of the latest write tells the lifetime; an answer that only read keeps it.
                if let split = usage["cache_creation"] as? [String: Any] {
                    if (Num.int(split["ephemeral_1h_input_tokens"]) ?? 0) > 0 { ttl = 3600 }
                    else if (Num.int(split["ephemeral_5m_input_tokens"]) ?? 0) > 0 { ttl = 300 }
                }
                let output = Num.int(usage["output_tokens"]) ?? 0
                // One answer is written as several entries (thinking, text, tool use): its request
                // went out before the first of them.
                let id = message["id"] as? String
                let sent = id != nil && id == lastMessage ? (found?.sent ?? before ?? time) : (before ?? time)
                lastMessage = id
                found = Cache(context: input + read + written + output, ttl: ttl ?? 3600, sent: sent,
                              read: read, written: written)
                before = time
            } else if type != "assistant", let time {
                // The prompt, a tool result, or whatever else started the next request (a wake is
                // not always written as "user").
                before = time
            }
        }
        found?.last = last
        return found
    }

    // MARK: The hook

    /// The Stop hook goes in with Claude Code's own hooks and the setting, and only into a Claude Code
    /// new enough to run it in the background (`asyncRewake` is in 2.1.303); goes out otherwise.
    static func syncHook() async {
        let wanted = Settings.cacheWarn && AgentHooks.status(.claude) != .off
        let version = await RouteGuard.claudeVersion()
        let recent = version.map { newEnough($0) } ?? true
        do {
            if wanted && recent {
                if AgentHooks.keepStatus() == .off { try AgentHooks.installKeep() } else { try AgentHooks.writeKeepScript() }
            } else if AgentHooks.keepStatus() != .off {
                try AgentHooks.uninstallKeep()
            }
        } catch {
            AgentActivity.trace("cache: hook not changed — \(error.localizedDescription)")
        }
    }

    nonisolated static func newEnough(_ version: String) -> Bool {
        let parts = version.split(separator: ".").map { Int($0) ?? 0 }
        let need = [2, 1, 303]
        for i in 0..<3 {
            let have = i < parts.count ? parts[i] : 0
            if have != need[i] { return have > need[i] }
        }
        return true
    }
}
