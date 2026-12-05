import Foundation

/// A Codex task written now and started by Cooldown the moment Codex has limit again,
/// through the official `codex exec` command line. Runs in the chosen folder only.
struct ScheduledTask: Codable, Identifiable, Equatable {
    enum State: String, Codable { case waiting, running, done, failed, cancelled }

    var id = UUID()
    var prompt: String
    var folder: String
    var canEdit: Bool
    var created = Date()
    var state: State = .waiting
    var started: Date?
    var finished: Date?
    var result: String?

    var title: String {
        let line = prompt.split(separator: "\n").first.map(String.init) ?? prompt
        return line.count > 70 ? String(line.prefix(70)) + "…" : line
    }
}

@MainActor
final class ScheduledRunner: ObservableObject {
    static let shared = ScheduledRunner()

    @Published private(set) var tasks: [ScheduledTask] = []
    private var processes: [UUID: Process] = [:]
    /// The list as last read from or written to disk: what this copy changed is told apart from
    /// what another Cooldown copy wrote meanwhile.
    private var stored: [ScheduledTask] = []
    /// Held while a task started here runs: another Cooldown copy then starts none.
    private var runLock: Int32 = -1
    /// The `codex exec` processes running now (the VPN guard pauses them with the route).
    var runningPids: [pid_t] { processes.values.filter(\.isRunning).map(\.processIdentifier) }
    private let url: URL
    private var logs: URL {
        let folder = Settings.appSupport.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    init(url: URL = Settings.appSupport.appendingPathComponent("scheduled.json")) {
        self.url = url
        if let data = try? Data(contentsOf: url), (try? JSONDecoder().decode([ScheduledTask].self, from: data)) == nil {
            // Unreadable (damaged, or from a version that wrote it differently): kept aside, not
            // overwritten by the next task added.
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
        }
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([ScheduledTask].self, from: data) {
            // A run interrupted by quitting Cooldown is not resumed silently; one another copy
            // is running right now is left alone.
            let elsewhere = Self.runningElsewhere(url)
            stored = saved
            tasks = saved.map { task in
                var task = task
                if task.state == .running && !elsewhere { task.state = .failed; task.result = L("Cooldown был закрыт во время выполнения.") }
                return task
            }
        }
    }

    var waiting: [ScheduledTask] { tasks.filter { $0.state == .waiting || $0.state == .running } }
    var recent: [ScheduledTask] { tasks.filter { $0.state != .waiting && $0.state != .running }.prefix(3).map { $0 } }

    func add(prompt: String, folder: String, canEdit: Bool) throws {
        var updated = tasks
        updated.insert(ScheduledTask(prompt: prompt, folder: folder, canEdit: canEdit), at: 0)
        try commit(updated)
        tick(limits: AppModel.shared.codex.snapshot)
    }

    func cancel(_ id: UUID) throws {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        var updated = tasks
        updated[index].state = .cancelled
        updated[index].finished = Date()
        try commit(updated)
        processes[id]?.terminate()
    }

    func remove(_ id: UUID) throws {
        try commit(tasks.filter { $0.id != id || $0.state == .running })
    }

    /// Starts waiting tasks once Codex has room again in both windows; one at a time.
    func tick(limits: LimitSnapshot?) {
        guard !AppModel.shared.demoActive, processes.isEmpty,
              let snapshot = limits, let session = snapshot.session else { return }
        let now = Date()
        let room = session.remaining(at: now) >= 5 && (snapshot.weekly?.remaining(at: now) ?? 100) >= 2
        guard room, RouteGuard.allows(.codex), let index = tasks.lastIndex(where: { $0.state == .waiting }) else { return }
        start(index)
    }

    private func start(_ index: Int) {
        var task = tasks[index]
        let id = task.id
        guard let binary = CodexPaths.binary(override: Settings.codexPath) else {
            fail(id, L("Не найдена программа codex."))
            return
        }
        guard FileManager.default.fileExists(atPath: task.folder) else {
            fail(id, L("Папка %@ не найдена.", "\(task.folder)"))
            return
        }
        guard runLock < 0, let lock = Self.lock(url, "scheduled.run.lock", wait: false) else {
            AgentActivity.trace("scheduled tasks: another Cooldown copy is running a task")
            return
        }
        let last = logs.appendingPathComponent("scheduled-\(task.id.uuidString)-answer.txt")
        let log = logs.appendingPathComponent("scheduled-\(task.id.uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let process = Process()
        process.executableURL = binary
        var arguments = ["exec", "--skip-git-repo-check", "-C", task.folder,
                         "-s", task.canEdit ? "workspace-write" : "read-only",
                         "-o", last.path]
        if task.canEdit { arguments.append("--approve-for-me") }
        // After "--": a prompt that starts with a dash is the prompt, never an option.
        arguments += ["--", task.prompt]
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: task.folder)
        if let handle = try? FileHandle(forWritingTo: log) {
            process.standardOutput = handle
            process.standardError = handle
        }
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in self?.finished(id, status: status, answer: last) }
        }
        do {
            // A crash after launch must leave a running record, never a second queued launch.
            task.state = .running
            task.started = Date()
            var starting = tasks
            starting[index] = task
            // Another copy may have run, cancelled or removed it since this one read the list.
            guard try commit(starting, unless: { disk in disk.first { $0.id == id }?.state != .waiting }) else {
                Self.unlock(lock)
                return
            }
            try process.run()
        } catch {
            Self.unlock(lock)
            fail(id, L("Не удалось запустить codex: %@", "\(error.localizedDescription)"))
            return
        }
        processes[id] = process
        runLock = lock
        let detail = L("Лимит Codex восстановился, задача запущена в папке %@.", "\(Stats.projectName(task.folder))")
        Notifier.shared.post(id: "scheduled-start-\(id)", title: L("Запланированная задача запущена"), body: "«\(task.title)». \(detail)",
                             toast: ToastContent(key: "scheduled-\(id)", kind: .reset, provider: .codex,
                                                 title: L("Запущено: «%@»", "\(task.title)"), body: detail, actions: [.open(.tasks)], life: .auto(10)))
    }

    private func finished(_ id: UUID, status: Int32, answer: URL) {
        processes[id] = nil
        if runLock >= 0 {
            Self.unlock(runLock)
            runLock = -1
        }
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        guard tasks[index].state == .running else { save(); return }
        let text = (try? String(contentsOf: answer, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tasks[index].finished = Date()
        tasks[index].state = status == 0 ? .done : .failed
        tasks[index].result = text.isEmpty ? (status == 0 ? L("Готово.") : L("Codex завершился с ошибкой (код %@). Подробности в журнале.", "\(status)")) : String(text.prefix(400))
        // Taken before saving: the merge with the stored list may reorder `tasks`.
        let task = tasks[index]
        save()
        let body = String((task.result ?? "").replacingOccurrences(of: "\n", with: " ").prefix(200))
        Notifier.shared.post(id: "scheduled-done-\(id)", title: task.state == .done ? L("Запланированная задача выполнена") : L("Запланированная задача не удалась"),
                             body: "«\(task.title)»: \(body)",
                             toast: ToastContent(key: "scheduled-\(id)", kind: task.state == .done ? .finished : .warning, provider: .codex,
                                                 title: (task.state == .done ? L("Выполнено: «") : L("Не удалось: «")) + task.title + "»",
                                                 body: body, actions: [.open(.tasks)], life: task.state == .done ? .auto(14) : .sticky))
        tick(limits: AppModel.shared.codex.snapshot)
    }

    private func fail(_ id: UUID, _ reason: String) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].state = .failed
        tasks[index].result = reason
        tasks[index].finished = Date()
        let title = tasks[index].title
        save()
        Notifier.shared.post(id: "scheduled-fail-\(id)", title: L("Запланированная задача не запущена"), body: reason,
                             toast: ToastCatalog.failure(L("Не запущено: «%@»", "\(title)"), reason, provider: .codex))
    }

    func logURL(_ task: ScheduledTask) -> URL { logs.appendingPathComponent("scheduled-\(task.id.uuidString).log") }

    private func save() {
        do { try commit(tasks) }
        catch {
            AgentActivity.trace("scheduled tasks: save failed: \(error.localizedDescription)")
            ToastController.shared.show(ToastCatalog.failure(L("Не удалось"), L("Не сохранилось: %@", error.localizedDescription)))
        }
    }

    /// Writes `updated` merged with what another Cooldown copy wrote since this one last read the
    /// file, all under a lock. Writes nothing and returns false when `unless` refuses the stored list.
    @discardableResult
    private func commit(_ updated: [ScheduledTask], unless refused: ([ScheduledTask]) -> Bool = { _ in false }) throws -> Bool {
        let fd = Self.lock(url, "scheduled.lock", wait: true)
        defer { fd.map(Self.unlock) }
        let disk = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([ScheduledTask].self, from: $0) } ?? stored
        if refused(disk) {
            tasks = Self.savedTasks(Self.merge(disk: disk, base: stored, mine: tasks))
            stored = disk
            return false
        }
        let merged = Self.savedTasks(Self.merge(disk: disk, base: stored, mine: updated))
        try Self.persist(merged, to: url)
        stored = merged
        tasks = merged
        return true
    }

    /// The stored list with this copy's own changes (from `base` to `mine`) applied: added, changed
    /// and removed tasks. Tasks this copy did not touch stay as the file has them.
    nonisolated static func merge(disk: [ScheduledTask], base: [ScheduledTask], mine: [ScheduledTask]) -> [ScheduledTask] {
        let before = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = Set(mine.map(\.id))
        var result = disk.filter { before[$0.id] == nil || kept.contains($0.id) }
        for task in mine.reversed() where before[task.id] != task {
            if let index = result.firstIndex(where: { $0.id == task.id }) {
                result[index] = task
            } else if before[task.id] == nil {
                result.insert(task, at: 0)
            }
        }
        return result
    }

    private static func lock(_ url: URL, _ name: String, wait: Bool) -> Int32? {
        let path = url.deletingLastPathComponent().appendingPathComponent(name).path
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private static func unlock(_ fd: Int32) {
        flock(fd, LOCK_UN)
        Darwin.close(fd)
    }

    /// Whether another Cooldown copy holds the run lock (is running a task right now).
    private static func runningElsewhere(_ url: URL) -> Bool {
        let path = url.deletingLastPathComponent().appendingPathComponent("scheduled.run.lock").path
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
        flock(fd, LOCK_UN)
        return false
    }

    static func persist(_ tasks: [ScheduledTask], to url: URL) throws {
        try JSONEncoder().encode(savedTasks(tasks)).write(to: url, options: .atomic)
    }

    static func savedTasks(_ tasks: [ScheduledTask]) -> [ScheduledTask] {
        var finished = 0
        return tasks.filter { task in
            if task.state == .waiting || task.state == .running { return true }
            finished += 1
            return finished <= 30
        }
    }
}
