import Foundation

/// A small permanent record per calendar day — tokens and their API-price estimate per agent,
/// finished tasks, Claude chats — for the year view. The detailed history keeps only 45 days;
/// days that leave it stay here (a few dozen bytes each). The past is filled in once from
/// whatever session files are still on disk.
@MainActor
final class DailyLog: ObservableObject {
    static let shared = DailyLog()

    struct Day: Codable, Equatable {
        var codexTokens = 0
        var claudeTokens = 0
        var codexDollars = 0.0
        var claudeDollars = 0.0
        var codexDone = 0
        var claudeDone = 0
        var chats = 0
        /// How much of the weekly limit was spent that day, in percent of the week.
        var codexWeek = 0.0
        var claudeWeek = 0.0

        init() {}

        // Older files lack newer fields: each is read if present, so no saved day is lost.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            codexTokens = try c.decodeIfPresent(Int.self, forKey: .codexTokens) ?? 0
            claudeTokens = try c.decodeIfPresent(Int.self, forKey: .claudeTokens) ?? 0
            codexDollars = try c.decodeIfPresent(Double.self, forKey: .codexDollars) ?? 0
            claudeDollars = try c.decodeIfPresent(Double.self, forKey: .claudeDollars) ?? 0
            codexDone = try c.decodeIfPresent(Int.self, forKey: .codexDone) ?? 0
            claudeDone = try c.decodeIfPresent(Int.self, forKey: .claudeDone) ?? 0
            chats = try c.decodeIfPresent(Int.self, forKey: .chats) ?? 0
            codexWeek = try c.decodeIfPresent(Double.self, forKey: .codexWeek) ?? 0
            claudeWeek = try c.decodeIfPresent(Double.self, forKey: .claudeWeek) ?? 0
        }
    }

    /// Weekly-limit spending per day from a series of readings (time, share used): rises add up;
    /// a large drop is a new week starting from zero. With the weekly reset times known
    /// (`resets`), only a drop near one of them is a new week: a drop anywhere else is the plan
    /// changing mid-week (an upgrade shrinks the share), and the new level is just the new base.
    nonisolated static func weekUse(_ readings: [(t: Date, used: Double)], resets: [Date] = []) -> [String: Double] {
        var result: [String: Double] = [:]
        var previous: (t: Date, used: Double)?
        for reading in readings.sorted(by: { $0.t < $1.t }) {
            var delta = 0.0
            if let previous {
                let change = reading.used - previous.used
                if change >= 0 {
                    delta = change
                } else if change < -3, resets.isEmpty || resets.contains(where: {
                    $0 >= previous.t.addingTimeInterval(-3600) && $0 <= reading.t.addingTimeInterval(3600)
                }) {
                    delta = reading.used
                }
            }
            previous = reading
            if delta > 0 { result[key(reading.t), default: 0] += delta }
        }
        return result
    }

    /// The weekly windows' reset times the samples know of.
    nonisolated static func weeklyResets(_ samples: [LimitSample]) -> [Date] {
        Array(Set(samples.lazy.filter { $0.kind == .weekly }.map(\.resetsAt)))
    }

    @Published private(set) var days: [String: Day] = [:]
    @Published private(set) var backfilling = false

    private let url = Settings.appSupport.appendingPathComponent("daily.json")
    private static let backfillKey = "dailyBackfillVersion"
    private static let backfillVersion = 2
    private var started = false

    nonisolated static let keyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // Follows the Mac's time zone as it changes (travel, the VPN guard's switch), not the one at launch.
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    nonisolated static func key(_ date: Date) -> String { keyFormatter.string(from: date) }

    /// Only reads what is saved (for drawing the window into a picture).
    func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        do {
            days = try JSONDecoder().decode([String: Day].self, from: data)
        } catch {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let backup = url.deletingLastPathComponent().appendingPathComponent("daily.json.corrupt-\(stamp)")
            try? FileManager.default.copyItem(at: url, to: backup)
            AgentActivity.trace("daily log unreadable, kept a copy at \(backup.lastPathComponent)")
            days = [:]
        }
    }

    func start() {
        guard !started else { return }
        started = true
        load()
        refresh()
        if UserDefaults.standard.integer(forKey: Self.backfillKey) < Self.backfillVersion { backfill() }
    }

    func day(_ date: Date) -> Day { days[Self.key(date)] ?? Day() }

    /// Recomputes the days the detailed history covers from it; older days are kept as they are.
    /// The sums go over weeks of buckets: worked out off the main thread, merged on it.
    func refresh() {
        let model = AppModel.shared
        guard !model.demoActive else { return }
        let codexBuckets = model.codex.buckets, claudeBuckets = model.claude.buckets
        let codexSamples = model.codex.samples, claudeSamples = model.claude.samples
        Task {
            let fresh = await Task.detached(priority: .utility) {
                Self.recompute(codexBuckets: codexBuckets, claudeBuckets: claudeBuckets, codexSamples: codexSamples, claudeSamples: claudeSamples)
            }.value
            guard !AppModel.shared.demoActive else { return }
            merge(fresh)
        }
    }

    nonisolated private static func recompute(codexBuckets: [TokenBucket], claudeBuckets: [TokenBucket],
                                              codexSamples: [LimitSample], claudeSamples: [LimitSample]) -> (days: [String: Day], codexWeek: [String: Double], claudeWeek: [String: Double]) {
        var fresh: [String: Day] = [:]
        add(codexBuckets, provider: .codex, into: &fresh)
        add(claudeBuckets, provider: .claude, into: &fresh)
        let codexWeek = weekUse(codexSamples.filter { $0.kind == .weekly }.map { ($0.t, $0.used) }, resets: weeklyResets(codexSamples))
        // Claude: Cooldown's readings plus Claude Desktop's own record, which reaches further back.
        let claudeReadings = claudeSamples.filter { $0.kind == .weekly }.map { ($0.t, $0.used) }
            + desktopReadings().compactMap { reading in reading.weekly.map { (reading.at, $0) } }
        let claudeWeek = weekUse(claudeReadings, resets: weeklyResets(claudeSamples))
        return (fresh, codexWeek, claudeWeek)
    }

    private func merge(_ fresh: (days: [String: Day], codexWeek: [String: Double], claudeWeek: [String: Double])) {
        var merged = days
        for (key, value) in fresh.days {
            var day = merged[key] ?? Day()
            // The detailed history is pruned after 45 days; a partially pruned old day must not
            // replace the permanent total with the few hours that are left.
            day.codexTokens = max(day.codexTokens, value.codexTokens)
            day.claudeTokens = max(day.claudeTokens, value.claudeTokens)
            day.codexDollars = max(day.codexDollars, value.codexDollars)
            day.claudeDollars = max(day.claudeDollars, value.claudeDollars)
            if value.chats > 0 { day.chats = max(day.chats, value.chats) }
            merged[key] = day
        }
        for (key, value) in fresh.codexWeek {
            var day = merged[key] ?? Day()
            day.codexWeek = max(day.codexWeek, value)
            merged[key] = day
        }
        for (key, value) in fresh.claudeWeek {
            var day = merged[key] ?? Day()
            day.claudeWeek = max(day.claudeWeek, value)
            merged[key] = day
        }
        if merged != days {
            days = merged
            save()
        }
    }

    /// Claude Desktop's usage record, read again only when the file changed (it is read after
    /// every history scan, and rewritten far less often).
    nonisolated private static let desktopLock = NSLock()
    nonisolated(unsafe) private static var desktopCache: (modified: Date, size: Int, readings: [ClaudeDesktopUsage.Reading])?

    nonisolated static func desktopReadings() -> [ClaudeDesktopUsage.Reading] {
        let attributes = try? FileManager.default.attributesOfItem(atPath: ClaudeDesktopUsage.url.path)
        guard let modified = attributes?[.modificationDate] as? Date, let size = (attributes?[.size] as? NSNumber)?.intValue else { return [] }
        desktopLock.lock()
        defer { desktopLock.unlock() }
        if let cache = desktopCache, cache.modified == modified, cache.size == size { return cache.readings }
        let readings = ClaudeDesktopUsage.all()
        desktopCache = (modified, size, readings)
        return readings
    }

    func countFinished(_ provider: ProviderID, at date: Date) {
        var day = days[Self.key(date)] ?? Day()
        if provider == .codex { day.codexDone += 1 } else { day.claudeDone += 1 }
        days[Self.key(date)] = day
        save()
    }

    nonisolated private static func add(_ buckets: [TokenBucket], provider: ProviderID, into result: inout [String: Day]) {
        for bucket in buckets {
            let key = Self.key(bucket.key.hour)
            let counts = bucket.counts
            var dollars = 0.0
            if let rate = Pricing.rate(for: bucket.key.model) {
                dollars = (Double(counts.freshInput) * rate.input + Double(counts.cached) * rate.cached + Double(counts.output) * rate.output) / 1_000_000
            }
            var day = result[key] ?? Day()
            if provider == .codex {
                day.codexTokens += counts.total
                day.codexDollars += dollars
            } else {
                day.claudeTokens += counts.total
                day.claudeDollars += dollars
            }
            result[key] = day
        }
    }

    private func save() {
        try? JSONEncoder().encode(days).write(to: url, options: .atomic)
    }

    // MARK: The past

    /// One pass over every session file still on disk (up to a year back), at low priority.
    /// Codex compresses old conversations (.jsonl.zst); they are read when the zstd tool is
    /// installed (Homebrew), otherwise skipped. Only days older than the detailed history are
    /// filled, so nothing is counted twice.
    private func backfill() {
        backfilling = true
        let horizon: TimeInterval = 400 * 86400
        let codexRoots = [CodexPaths.sessions, CodexPaths.home.appendingPathComponent("archived_sessions")]
        let claudeRoot = ClaudePaths.projects
        Task.detached(priority: .background) {
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-backfill-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temporary) }
            Self.unpackCompressed(codexRoots, into: temporary, horizon: horizon)
            let codex = CodexHistoryScanner(roots: codexRoots + [temporary], horizon: horizon).scan(cursors: [:]) { _ in }
            let claude = ClaudeHistoryScanner(root: claudeRoot, horizon: horizon).scan(cursors: [:]) { _ in }
            let codexBuckets = codex.tokens.map { TokenBucket(key: $0.key, counts: $0.value) }
            let claudeBuckets = claude.tokens.map { TokenBucket(key: $0.key, counts: $0.value) }
            let codexWeek = Self.weekUse(codex.samples.filter { $0.kind == .weekly }.map { ($0.t, $0.used) }, resets: Self.weeklyResets(codex.samples))
            await MainActor.run { DailyLog.shared.finishBackfill(codex: codexBuckets, claude: claudeBuckets, codexWeek: codexWeek) }
        }
    }

    private func finishBackfill(codex: [TokenBucket], claude: [TokenBucket], codexWeek: [String: Double]) {
        var past: [String: Day] = [:]
        Self.add(codex, provider: .codex, into: &past)
        Self.add(claude, provider: .claude, into: &past)
        // The days the detailed history covers are already right; only older ones are filled.
        let model = AppModel.shared
        let covered = (model.codex.buckets + model.claude.buckets).map(\.key.hour).min() ?? Date()
        let firstCovered = Self.key(covered)
        for (key, value) in past where key < firstCovered && days[key] == nil {
            days[key] = value
        }
        for (key, value) in codexWeek where key < firstCovered && (days[key]?.codexWeek ?? 0) == 0 {
            days[key, default: Day()].codexWeek = value
        }
        save()
        backfilling = false
        UserDefaults.standard.set(Self.backfillVersion, forKey: Self.backfillKey)
    }

    nonisolated private static func unpackCompressed(_ roots: [URL], into folder: URL, horizon: TimeInterval) {
        let tool = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let tool else { return }
        let cutoff = Date().addingTimeInterval(-horizon)
        for root in roots {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for case let url as URL in walker where url.lastPathComponent.hasSuffix(".jsonl.zst") {
                guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      modified >= cutoff else { continue }
                let out = folder.appendingPathComponent(String(url.lastPathComponent.dropLast(4)))
                let process = Process()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = ["-d", "-q", "-f", url.path, "-o", out.path]
                try? process.run()
                process.waitUntilExit()
                // Keep the original's date so the reader's year limit treats it the same way.
                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: out.path)
            }
        }
    }
}
