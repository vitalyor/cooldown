import AppKit
import Darwin

// MARK: Freezing apps

/// Pauses an app's processes the way the system does (SIGSTOP) and lets them go on (SIGCONT):
/// nothing is closed or lost, an answer half-received goes on where it stopped. A small watcher
/// outside Cooldown lets them go if Cooldown itself stops, so nothing stays frozen by mistake.
@MainActor
final class Freezer {
    static let shared = Freezer()

    private(set) var frozen: [pid_t] = []
    /// Shells held so the agent they run in the foreground stays their job (see `terminal`).
    private(set) var shells: [pid_t] = []
    private(set) var frozenNames: [String] = []

    static var file: URL { RouteGuard.dir.appendingPathComponent("frozen") }
    /// Which Cooldown froze them: a watcher left by an earlier run lets nothing go once a new run
    /// has taken over (it would undo the new run's pause).
    static var owner: URL { RouteGuard.dir.appendingPathComponent("frozen-owner") }

    /// When the Mac started: process ids from before a restart belong to other processes now.
    static var bootTime: Int {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        return sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 ? Int(boot.tv_sec) : 0
    }

    /// What else belongs to an app though it lives elsewhere: Claude Desktop runs its own Claude
    /// Code from its support folder.
    static func extraFolders(_ bundleID: String) -> [String] {
        guard bundleID == "com.anthropic.claudefordesktop" else { return [] }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/Library/Application Support/Claude/claude-code/"]
    }

    /// Running apps with these bundle ids: their folders (the app and what belongs to it) and
    /// names (`--guard-test` swaps it).
    static var resolve: (Set<String>) -> [(folders: [String], name: String)] = { ids in
        NSWorkspace.shared.runningApplications.filter { ids.contains($0.bundleIdentifier ?? "") }.compactMap { app in
            guard let path = app.bundleURL?.path else { return nil }
            return ([path + "/"] + extraFolders(app.bundleIdentifier ?? ""), app.localizedName ?? (path as NSString).lastPathComponent)
        }
    }

    /// Exactly these apps frozen (with the command-line agents of `terminal` running in a
    /// terminal, and `own`: Cooldown's own processes that must pause too), every other one let go.
    /// `onlyThaw` (offline): nothing new is frozen, what no longer needs it goes on.
    func set(_ bundleIDs: Set<String>, terminal: [GuardService] = [], own: [pid_t] = [], onlyThaw: Bool = false) {
        let running = Self.resolve(bundleIDs)
        let table = running.isEmpty && terminal.isEmpty && own.isEmpty ? [:] : Self.table()
        var targets = Set(Self.processes(in: running.map(\.folders), table: table))
        // Cooldown's own processes with what they started (npm's codex runs the real one as a child).
        var queue = own
        while let pid = queue.popLast() {
            guard targets.insert(pid).inserted else { continue }
            queue.append(contentsOf: table.filter { $0.value.parent == pid }.map(\.key))
        }
        var names = Set(running.map(\.name))
        var held = Set<pid_t>()
        if !terminal.isEmpty {
            let agents = Self.terminal(terminal, table: table)
            targets.formUnion(agents.pids)
            held = agents.shells.subtracting(targets)
            names.formUnion(agents.names)
        }
        if onlyThaw {
            targets.formIntersection(frozen)
            held.formIntersection(shells)
        }
        let newTargets = targets.sorted(), newShells = held.sorted()
        // A shell that saw its job stop would take the terminal back and leave the agent in the
        // background: the shell is held first and let go last.
        for pid in newShells where !shells.contains(pid) { kill(pid, SIGSTOP) }
        for pid in frozen where !targets.contains(pid) { kill(pid, SIGCONT) }
        for pid in newTargets where !frozen.contains(pid) { kill(pid, SIGSTOP) }
        for pid in shells where !held.contains(pid) { kill(pid, SIGCONT) }
        let changed = newTargets != frozen || newShells != shells
        frozen = newTargets
        shells = newShells
        frozenNames = targets.isEmpty ? [] : names.sorted()
        guard changed else { return }
        persist()
        restartWatcher()
    }

    func thawAll() { set([]) }

    /// After a crash: whatever the last run froze goes on.
    static func recover() {
        // From now on this run owns the pauses: an earlier run's watcher stands down.
        try? "\(getpid())".write(to: owner, atomically: true, encoding: .utf8)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: file)
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        // Written since the Mac last started, or the ids may now be other processes (a job someone
        // stopped on purpose): left alone then.
        if let first = words.first, first.hasPrefix("boot=") {
            guard Int(first.dropFirst(5)) == bootTime else { return }
            words.removeFirst()
        }
        for pid in words.compactMap({ pid_t($0) }) where pid > 1 { kill(pid, SIGCONT) }
    }

    /// The agents first, their shells last: the order they are let go in.
    private var all: [pid_t] { frozen + shells }

    private func persist() {
        if all.isEmpty {
            try? FileManager.default.removeItem(at: Self.file)
        } else {
            try? (["boot=\(Self.bootTime)"] + all.map(String.init)).joined(separator: " ").write(to: Self.file, atomically: true, encoding: .utf8)
        }
    }

    /// A small shell outside Cooldown: once Cooldown is gone (crash, force quit) the frozen apps go
    /// on within two seconds. Started in a session of its own, so whatever ends Cooldown's process
    /// group does not take it along.
    private func restartWatcher() {
        if watcher > 0 {
            // At once (a TERM would wait out its `sleep`), and reaped: no zombie per freeze.
            kill(watcher, SIGKILL)
            waitpid(watcher, nil, 0)
            watcher = 0
        }
        guard !all.isEmpty else { return }
        try? "\(getpid())".write(to: Self.owner, atomically: true, encoding: .utf8)
        let list = all.map(String.init).joined(separator: " ")
        // Only while this run still owns the pauses ($1 names who does).
        let script = "while kill -0 \(getpid()) 2>/dev/null; do sleep 2; done; "
            + "[ \"$(cat \"$1\" 2>/dev/null)\" = \(getpid()) ] || exit 0; kill -CONT \(list) 2>/dev/null; rm -f \"$0\""
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Its own session, and none of Cooldown's open files (a pipe it held open would keep a
        // read elsewhere waiting).
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in 0...2 { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        let arguments = ["/bin/sh", "-c", script, Self.file.path, Self.owner.path]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        if posix_spawn(&pid, "/bin/sh", &actions, &attributes, &argv, environ) == 0 { watcher = pid }
    }

    private var watcher: pid_t = 0

    struct Entry { var parent: pid_t; var group: pid_t; var foreground: pid_t; var tty: UInt32; var terminal: Bool; var program: String }

    /// Every process once: parent, process group, terminal and program.
    static func table() -> [pid_t: Entry] {
        var table: [pid_t: Entry] = [:]
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in allPids() {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { continue }
            let program = proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? String(cString: path) : ""
            table[pid] = Entry(parent: pid_t(info.pbi_ppid), group: pid_t(info.pbi_pgid), foreground: pid_t(info.e_tpgid),
                               tty: info.e_tdev, terminal: info.pbi_flags & 0xC0 != 0, // PROC_FLAG_CONTROLT | PROC_FLAG_CTTY
                               program: program)
        }
        return table
    }

    /// Whether a process is Cooldown or was started by it (never frozen, except `own`).
    private static func descendsFromMe(_ pid: pid_t, _ table: [pid_t: Entry]) -> Bool {
        let me = onlyUnderForTest != nil ? -1 : getpid()
        var current = pid
        for _ in 0..<64 {
            if current == me { return true }
            guard let parent = table[current]?.parent, parent > 1, parent != current else { return false }
            current = parent
        }
        return false
    }

    /// The processes of these apps. Each app is a list of folders: its bundle first, then what
    /// else belongs to it. Taken: processes running a program from the bundle, and their
    /// descendants running a program from any of the folders. Never taken: Cooldown and
    /// anything it started, processes attached to a terminal (stopping those hands the terminal
    /// back to the shell), and other programs an agent started (dev servers, tunnels, proxies).
    static func processes(in apps: [[String]], table given: [pid_t: Entry]? = nil) -> [pid_t] {
        let apps = apps.filter { !$0.isEmpty }
        guard !apps.isEmpty else { return [] }
        let table = given ?? Self.table()
        var children: [pid_t: [pid_t]] = [:]
        for (pid, info) in table { children[info.parent, default: []].append(pid) }
        var result = Set<pid_t>()
        for folders in apps {
            let bundle = folders[0]
            var queue = table.filter { $0.value.program.hasPrefix(bundle) }.map(\.key)
            while let pid = queue.popLast() {
                guard let info = table[pid], !info.terminal, !descendsFromMe(pid, table),
                      folders.contains(where: { info.program.hasPrefix($0) }), result.insert(pid).inserted else { continue }
                queue.append(contentsOf: children[pid] ?? [])
            }
        }
        return result.subtracting([getpid()]).sorted()
    }

    /// Command-line agents of these services running in a terminal (`claude`, `codex`, `agy`…,
    /// or node running their package), never Cooldown's own; and for an agent that is its
    /// terminal's foreground job, the shell it was started from. Only the agents themselves:
    /// what they started (dev servers, tunnels, proxies) runs on.
    static func terminal(_ services: [GuardService], table given: [pid_t: Entry]? = nil) -> (pids: Set<pid_t>, shells: Set<pid_t>, names: Set<String>) {
        let table = given ?? Self.table()
        func matches(_ pid: pid_t, _ entry: Entry, _ service: GuardService) -> Bool {
            let agent = service.terminalAgents
            let name = (entry.program as NSString).lastPathComponent
            if agent.names.contains(name) || agent.paths.contains(where: entry.program.contains) { return true }
            guard ["node", "bun", "deno", "python", "python3"].contains(name) else { return false }
            // `node /opt/homebrew/bin/claude`: the script named like the agent, or its real place
            // inside the package (the bin entry is a link into node_modules).
            let argv = arguments(pid)
            let scripts = argv.dropFirst().prefix(1).flatMap { [$0, URL(fileURLWithPath: $0).resolvingSymlinksInPath().path] }
            if scripts.contains(where: { agent.names.contains(($0 as NSString).lastPathComponent) }) { return true }
            let line = (argv + scripts).joined(separator: " ")
            return agent.args.contains(where: line.contains)
        }
        var pids = Set<pid_t>(), shells = Set<pid_t>(), names = Set<String>()
        for (pid, entry) in table where entry.terminal && pid != getpid() && !descendsFromMe(pid, table) {
            if let only = onlyUnderForTest, !entry.program.hasPrefix(only) { continue }
            guard let service = services.first(where: { matches(pid, entry, $0) }) else { continue }
            pids.insert(pid)
            names.insert(service.terminalName)
            if entry.group == entry.foreground, entry.parent > 1, let shell = table[entry.parent],
               shell.terminal, shell.tty == entry.tty, shell.group != entry.group {
                shells.insert(entry.parent)
            }
        }
        return (pids, shells, names)
    }

    /// `--guard-test-terminal` only: its agents run under a `script` the test itself started, and
    /// only programs in this folder are looked at (a real Claude Code in a terminal is never touched).
    nonisolated(unsafe) static var onlyUnderForTest: String?

    /// The command line of a process (its arguments only, not its environment).
    private static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        // argc, the program path, NUL padding, then argc arguments; the environment follows.
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var fields: [String] = []
        var current: [UInt8] = []
        var index = 4
        // Skip the program path and the padding after it.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        while index < size, fields.count < argc {
            if buffer[index] == 0 {
                fields.append(String(decoding: current, as: UTF8.self))
                current = []
            } else {
                current.append(buffer[index])
            }
            index += 1
        }
        return fields
    }

    private static func allPids() -> [pid_t] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        guard capacity > 64 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        return Array(pids.prefix(max(0, count))).filter { $0 > 1 }
    }
}
