import Foundation

/// Codex's official `app-server`: reads limits, the list of conversations and a conversation's
/// saved history, and puts messages into (or takes them out of) a conversation's own queue
/// (`CodexQueue`). Nothing else can be called through it: it starts no turns and answers nothing.
final class CodexOfficial {
    static let allowed: Set<String> = ["account/rateLimits/read", "thread/list", "thread/read", "thread/goal/get",
                                       "thread/queue/list", "thread/queue/add", "thread/queue/delete"]

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var lines = LineBuffer()
    private var nextId = 1
    private let deadline: Date

    /// Starts `codex app-server` and introduces Cooldown. The whole session ends by `timeout`.
    init(timeout: TimeInterval = 20) throws {
        guard let binary = CodexPaths.binary(override: Settings.codexPath) else { throw CodexError.binaryNotFound }
        deadline = Date().addingTimeInterval(timeout)
        process.executableURL = binary
        process.arguments = ["app-server", "--stdio"]
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = CodexPaths.home.path
        environment["PATH"] = [binary.deletingLastPathComponent().path, "/usr/bin", "/bin", "/usr/sbin", "/sbin",
                               "/opt/homebrew/bin", "/usr/local/bin"].joined(separator: ":")
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // If the server dies, writing to it must fail with an error, not kill Cooldown with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        do {
            _ = try call("initialize", ["clientInfo": ["name": "cooldown", "version": "1.0"],
                                        "capabilities": ["experimentalApi": true]], setup: true)
            try post(["method": "initialized"])
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    func close() {
        if process.isRunning { process.terminate() }
        try? input.fileHandleForWriting.close()
    }

    func rateLimits() throws -> [String: Any] { try call("account/rateLimits/read", nil) }

    /// One saved conversation with its turns.
    func readThread(_ id: String) throws -> [String: Any] {
        let result = try call("thread/read", ["threadId": id, "includeTurns": true])
        guard let thread = result["thread"] as? [String: Any] else { throw CodexError.unexpected }
        let written = (thread["path"] as? String).flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }
        return ResumeRules.markRunning(thread, appSince: CodexApp.launched, written: written, now: Date())
    }

    /// The conversation's state as far as it is saved, in the shape `ResumeRules` decides on.
    func state(_ id: String) throws -> [String: Any] {
        let thread = try readThread(id)
        // A Codex without goals has none; a queue that cannot be read is an error.
        return ResumeRules.savedState(thread, queue: try queued(id), goal: (try? call("thread/goal/get", ["threadId": id]))?["goal"])
    }

    func queued(_ id: String) throws -> [[String: Any]] {
        (try call("thread/queue/list", ["threadId": id, "limit": 100])["data"] as? [[String: Any]]) ?? []
    }

    func enqueue(_ id: String, text: String, messageId: String) throws -> String {
        let reply = try call("thread/queue/add", ["threadId": id, "clientUserMessageId": messageId,
                                                  "input": [["type": "text", "text": text, "text_elements": [Any]()]]])
        guard let entry = JSON.dig(reply, "queuedSubmission", "id") as? String else { throw CodexError.unexpected }
        return entry
    }

    /// False when it was no longer there: Codex took it.
    func unqueue(_ id: String, entry: String) throws -> Bool {
        JSON.bool(try call("thread/queue/delete", ["threadId": id, "queuedSubmissionId": entry])["deleted"]) == true
    }

    /// Every conversation, page by page (a cursor seen twice means something is wrong).
    func listThreads(archived: Bool) throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            var params: [String: Any] = ["limit": 100, "archived": archived, "sortKey": "updated_at", "modelProviders": [String](),
                                         "sourceKinds": ["cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
                                                         "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown"]]
            cursor.map { params["cursor"] = $0 }
            let result = try call("thread/list", params)
            rows += (result["data"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            cursor = JSON.nonEmptyString(result["nextCursor"])
            if let cursor, !seen.insert(cursor).inserted { throw CodexError.unexpected }
        } while cursor != nil
        return rows
    }

    // MARK: Wire

    private func call(_ method: String, _ params: [String: Any]?, setup: Bool = false) throws -> [String: Any] {
        guard setup || Self.allowed.contains(method) else { throw CodexError.unexpected }
        let id = nextId
        nextId += 1
        var message: [String: Any] = ["id": id, "method": method]
        if let params { message["params"] = params }
        try post(message)
        while true {
            let line = try readLine()
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  JSON.number(object["id"]) == Double(id) else { continue }   // notifications and the like
            if let error = object["error"] as? [String: Any] {
                throw CodexError.server(error["message"] as? String ?? L("без описания"))
            }
            guard let result = object["result"] as? [String: Any] else { throw CodexError.unexpected }
            return result
        }
    }

    private func post(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func readLine() throws -> Data {
        let handle = output.fileHandleForReading
        while true {
            if let line = lines.next() { return line }
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { close(); throw CodexError.timeout }
            var item = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, Int32(min(left, 1) * 1000) + 1)
            if ready < 0 && errno != EINTR { throw CodexError.exited }
            guard ready > 0 else { continue }
            let chunk = handle.availableData
            if chunk.isEmpty { throw CodexError.exited }
            lines.append(chunk)
        }
    }
}

/// Newline-separated messages arriving in chunks. A long conversation comes as one line of many
/// megabytes: the bytes already searched are not searched again, and taking a line does not
/// copy the rest of the buffer, so reading stays linear in the size of the data.
struct LineBuffer {
    private var data = Data()
    /// Where the unread part starts, and how much of it is known to hold no newline.
    private var start = 0
    private var scanned = 0

    mutating func append(_ chunk: Data) { data.append(chunk) }

    mutating func next() -> Data? {
        let from = start + scanned
        let found: Int? = data.withUnsafeBytes { raw in
            guard raw.count > from, let base = raw.baseAddress,
                  let hit = memchr(base + from, 0x0A, raw.count - from) else { return nil }
            return base.distance(to: UnsafeRawPointer(hit))
        }
        guard let newline = found else {
            scanned = data.count - start
            return nil
        }
        let line = data.subdata(in: data.startIndex + start ..< data.startIndex + newline)
        start = newline + 1
        scanned = 0
        // Drop what was read once it is most of the buffer: one copy now and then, not per line.
        if start == data.count {
            data.removeAll(keepingCapacity: true)
            start = 0
        } else if start > 1 << 20 && start * 2 > data.count {
            data.removeSubrange(data.startIndex ..< data.startIndex + start)
            start = 0
        }
        return line
    }
}
