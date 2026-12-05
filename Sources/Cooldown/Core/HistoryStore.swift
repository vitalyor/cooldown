import Foundation

struct FileCursor: Codable, Equatable {
    var offset: UInt64
    var size: UInt64
    var cwd: String?
    var model: String?
    var lastTotals: TokenCounts?
    /// Recently counted responses by id, for logs that repeat one response on several lines.
    var seen: [String: TokenCounts]?
    /// The ids in `seen`, oldest first, so the oldest is the one let go. Optional: older files
    /// read without it, and older versions ignore it.
    var seenOrder: [String]?

    /// How many recent responses a cursor remembers: repeats of one response sit next to each other.
    static let seenLimit = 8

    /// Remembers `id` as the most recent one, letting go of the oldest past the limit.
    mutating func remember(_ id: String, _ counts: TokenCounts) {
        var seen = self.seen ?? [:]
        var order = (seenOrder ?? []).filter { seen[$0] != nil && $0 != id }
        // Ids from a file written before the order was kept: oldest, in no particular order.
        let known = Set(order)
        order.insert(contentsOf: seen.keys.filter { $0 != id && !known.contains($0) }.sorted(), at: 0)
        order.append(id)
        seen[id] = counts
        while order.count > Self.seenLimit { seen.removeValue(forKey: order.removeFirst()) }
        self.seen = seen
        seenOrder = order
    }
}

extension FileCursor {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The offset is what keeps a file from being counted twice: no default for it.
        offset = try c.decode(UInt64.self, forKey: .offset)
        size = (try? c.decodeIfPresent(UInt64.self, forKey: .size)) ?? offset
        cwd = try? c.decodeIfPresent(String.self, forKey: .cwd)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        lastTotals = try? c.decodeIfPresent(TokenCounts.self, forKey: .lastTotals)
        seen = try? c.decodeIfPresent([String: TokenCounts].self, forKey: .seen)
        seenOrder = try? c.decodeIfPresent([String].self, forKey: .seenOrder)
    }
}

/// What a history scan found since the cursors it was given.
struct ScanOutput {
    var tokens: [BucketKey: TokenCounts] = [:]
    var samples: [LimitSample] = []
    var cursors: [String: FileCursor] = [:]
}

/// Reads one agent's local session files incrementally.
protocol HistoryScanning {
    func scan(cursors: [String: FileCursor], progress: (Double) -> Void) -> ScanOutput
}

/// For a provider whose usage history Cooldown does not read.
struct NoHistory: HistoryScanning {
    func scan(cursors: [String: FileCursor], progress: (Double) -> Void) -> ScanOutput { ScanOutput() }
}

/// Invariant: `samples` is always the output of `thin` (sorted by time, one per window per slot),
/// which lets `add` re-thin only the recent tail.
struct HistoryFile: Codable {
    var version = 1
    var buckets: [TokenBucket] = []
    var samples: [LimitSample] = []
    var cursors: [String: FileCursor] = [:]
    /// The last reading of the limits: shown at once after a restart, till a fresh one comes.
    var last: LimitSnapshot?

    static let horizon: TimeInterval = 45 * 86400
    /// Past this age a chart needs no two-minute detail: one point per window per ten minutes.
    static let fineHorizon: TimeInterval = 7 * 86400
    static let slotSeconds: Double = 120
    static let coarseSlotSeconds: Double = 600

    static func slot(_ t: Date, _ seconds: Double = slotSeconds) -> Int { Int(t.timeIntervalSince1970 / seconds) }

    /// The token counts and cursors with a scan taken in (the samples go through `add`).
    mutating func mergeTokens(_ scan: ScanOutput) {
        if !scan.tokens.isEmpty {
            var sums: [BucketKey: TokenCounts] = [:]
            for bucket in buckets { sums[bucket.key, default: TokenCounts()] = sums[bucket.key, default: TokenCounts()] + bucket.counts }
            for (key, counts) in scan.tokens { sums[key, default: TokenCounts()] = sums[key, default: TokenCounts()] + counts }
            buckets = sums.map { TokenBucket(key: $0.key, counts: $0.value) }.sorted { $0.key.hour < $1.key.hour }
        }
        for (path, cursor) in scan.cursors { cursors[path] = cursor }
    }

    mutating func merge(_ scan: ScanOutput) {
        mergeTokens(scan)
        add(samples: scan.samples)
    }

    /// The index of the first sample at or after `t` (samples are sorted by time).
    func firstIndex(atOrAfter t: Date) -> Int {
        var low = 0, high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].t < t { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The latest sample of `kind` held in the slot of `t`: two minutes, or ten for samples past
    /// the fine horizon (those are kept coarser).
    private func held(at t: Date, kind: WindowKind, now: Date) -> LimitSample? {
        let seconds = t < now.addingTimeInterval(-Self.fineHorizon) ? Self.coarseSlotSeconds : Self.slotSeconds
        let start = Date(timeIntervalSince1970: Double(Self.slot(t, seconds)) * seconds)
        let end = start.addingTimeInterval(seconds)
        var index = firstIndex(atOrAfter: start)
        var found: LimitSample?
        while index < samples.count, samples[index].t < end {
            if samples[index].kind == kind, found.map({ samples[index].t >= $0.t }) ?? true { found = samples[index] }
            index += 1
        }
        return found
    }

    /// Adds readings and re-thins only from the earliest new one on: the same result as thinning
    /// everything again, without going over weeks of samples for every reading. Returns whether
    /// anything changed.
    @discardableResult
    mutating func add(samples new: [LimitSample], now: Date = Date()) -> Bool {
        // A reading that changes nothing is left out: its slot already holds a later one (it would
        // lose anyway), or the same numbers a moment earlier.
        let fresh = new.filter { sample in
            guard let held = held(at: sample.t, kind: sample.kind, now: now) else { return true }
            if held.t >= sample.t { return false }
            return !(held.used == sample.used && abs(held.resetsAt.timeIntervalSince(sample.resetsAt)) < 10 * 60)
        }
        guard let earliest = fresh.map(\.t).min() else { return false }
        let slotStart = Date(timeIntervalSince1970: Double(Self.slot(earliest)) * Self.slotSeconds)
        let split = firstIndex(atOrAfter: slotStart)
        // The reset times the thinning carries into the tail: the last one of each kind before it.
        var seed: [WindowKind: Date] = [:]
        var index = split - 1
        while index >= 0, seed.count < WindowKind.allCases.count {
            if seed[samples[index].kind] == nil { seed[samples[index].kind] = samples[index].resetsAt }
            index -= 1
        }
        let tail = Self.thin(Array(samples[split...]) + fresh, seed: seed)
        samples.replaceSubrange(split..., with: tail)
        return true
    }

    /// One point per window per two minutes (the latest one) is plenty for any chart here.
    /// `seed`: the reset time each kind had just before these samples.
    static func thin(_ all: [LimitSample], seed: [WindowKind: Date] = [:]) -> [LimitSample] {
        var latest: [String: LimitSample] = [:]
        for sample in all {
            let key = "\(sample.kind.rawValue)-\(slot(sample.t))"
            if let existing = latest[key], existing.t >= sample.t { continue }
            latest[key] = sample
        }
        // One window, one reset time: sources give the same reset a minute apart (15:59 vs 16:00),
        // which would otherwise split a window in two in every statistic grouped by reset.
        var current = seed
        return latest.values.sorted { $0.t < $1.t }.map { sample in
            var sample = sample
            if let reset = current[sample.kind], abs(reset.timeIntervalSince(sample.resetsAt)) < 10 * 60 {
                sample.resetsAt = reset
            } else {
                current[sample.kind] = sample.resetsAt
            }
            return sample
        }
    }

    /// Samples older than `cutoff` kept at one per window per ten minutes (the latest), the rest
    /// as they are. Reset times are already one per window, so they are not touched.
    static func coarsened(_ samples: [LimitSample], before cutoff: Date) -> [LimitSample] {
        var old: [String: LimitSample] = [:]
        var recent: [LimitSample] = []
        for sample in samples {
            guard sample.t < cutoff else { recent.append(sample); continue }
            let key = "\(sample.kind.rawValue)-\(slot(sample.t, coarseSlotSeconds))"
            if let existing = old[key], existing.t >= sample.t { continue }
            old[key] = sample
        }
        return old.values.sorted { $0.t < $1.t } + recent
    }

    /// Drops samples past the horizon. Returns whether any went.
    @discardableResult
    mutating func pruneSamples(now: Date) -> Bool {
        let cut = firstIndex(atOrAfter: now.addingTimeInterval(-Self.horizon))
        guard cut > 0 else { return false }
        samples.removeSubrange(..<cut)
        return true
    }

    /// Drops token counts past the horizon, and the cursors of files that are gone or too old to
    /// be read again. `listed`: the files the scan just saw. A moved file (Codex moves continued
    /// conversations to archived_sessions) was listed at its new place with its cursor carried
    /// over by name, so the old path's cursor is no longer needed. When nothing was listed (the
    /// folders unreadable for a moment) every cursor stays: without them all would be counted again.
    mutating func pruneTokens(now: Date, listed: Set<String>) {
        let cutoff = now.addingTimeInterval(-Self.horizon)
        buckets.removeAll { $0.key.hour < cutoff }
        guard !listed.isEmpty else { return }
        cursors = cursors.filter { path, _ in
            if listed.contains(path) { return true }
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return false }
            return modified >= cutoff
        }
    }

    mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.horizon)
        buckets.removeAll { $0.key.hour < cutoff }
        pruneSamples(now: now)
    }

    /// A file as read from disk, made ready for use: old detail thinned out, one reset time per
    /// window, and no "last reading" from the future (the clock was set back since).
    static func prepared(_ file: HistoryFile, now: Date) -> HistoryFile {
        var file = file
        // Files from earlier versions may hold one window under two reset times.
        file.samples = thin(coarsened(file.samples, before: now.addingTimeInterval(-fineHorizon)))
        if file.last?.isFutureDated(now) == true { file.last = nil }
        return file
    }
}

extension HistoryFile {
    // Lenient: one unreadable part does not cost the whole history. Token counts and the cursors
    // that say what they cover go together: if either cannot be read, both start over and the
    // next scan counts everything once (not twice).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        samples = (try? c.decodeIfPresent(Lossy<LimitSample>.self, forKey: .samples))?.items ?? []
        last = try? c.decodeIfPresent(LimitSnapshot.self, forKey: .last)
        if let cursors = try? c.decode([String: FileCursor].self, forKey: .cursors),
           let buckets = try? c.decode(Lossy<TokenBucket>.self, forKey: .buckets) {
            self.cursors = cursors
            self.buckets = buckets.items
        }
    }
}

final class HistoryStore {
    let url: URL
    private let queue = DispatchQueue(label: "cooldown.history.save")

    init(provider: ProviderID) {
        url = Settings.appSupport.appendingPathComponent("history-\(provider.rawValue).json")
    }

    func load() -> HistoryFile {
        guard let data = try? Data(contentsOf: url) else { return HistoryFile() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        do {
            return try decoder.decode(HistoryFile.self, from: data)
        } catch {
            // Do not let the next save quietly replace a file that may still be recoverable.
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let backup = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)")
            try? FileManager.default.copyItem(at: url, to: backup)
            AgentActivity.trace("history \(url.lastPathComponent): unreadable, kept a copy at \(backup.lastPathComponent)")
            return HistoryFile()
        }
    }

    /// Writes in the background, after any write already queued.
    func save(_ history: HistoryFile) {
        queue.async { Self.write(history, to: self.url) }
    }

    /// Writes before returning (quitting), after any write already queued.
    func saveNow(_ history: HistoryFile) {
        queue.sync { Self.write(history, to: self.url) }
    }

    private static func write(_ history: HistoryFile, to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        if let data = try? encoder.encode(history) { try? data.write(to: url, options: .atomic) }
    }
}

/// Line-by-line reading of an append-only log from a byte offset, shared by the scanners.
enum JSONLReader {
    /// Calls `line` for every complete line after `cursor.offset` and moves the offset past it.
    static func read(_ url: URL, cursor: inout FileCursor, advanced: (UInt64) -> Void,
                     line: (UnsafePointer<UInt8>, Int, inout FileCursor) -> Void) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: cursor.offset) } catch { return }

        var pending = Data()
        while true {
            guard let chunk = try? handle.read(upToCount: 8 << 20), !chunk.isEmpty else { break }
            pending.append(chunk)
            var consumed = 0
            pending.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let count = raw.count
                var start = 0
                while start < count {
                    guard let hit = memchr(base + start, 0x0A, count - start) else { break }
                    let end = base.distance(to: UnsafePointer<UInt8>(hit.assumingMemoryBound(to: UInt8.self)))
                    if end - start > 2 { line(base + start, end - start, &cursor) }
                    start = end + 1
                }
                consumed = start
            }
            if consumed > 0 {
                cursor.offset += UInt64(consumed)
                advanced(UInt64(consumed))
                pending = pending.subdata(in: pending.index(pending.startIndex, offsetBy: consumed)..<pending.endIndex)
            }
        }
    }

    static func contains(_ bytes: UnsafePointer<UInt8>, _ count: Int, _ pattern: [UInt8]) -> Bool {
        let length = pattern.count
        guard count >= length, let first = pattern.first else { return false }
        return pattern.withUnsafeBufferPointer { needle in
            var i = 0
            while i <= count - length {
                guard let hit = memchr(bytes + i, Int32(first), count - length + 1 - i) else { return false }
                let at = bytes.distance(to: UnsafePointer<UInt8>(hit.assumingMemoryBound(to: UInt8.self)))
                if memcmp(bytes + at, needle.baseAddress!, length) == 0 { return true }
                i = at + 1
            }
            return false
        }
    }

    /// Files under `root` whose name matches, changed within the horizon, sorted by path.
    static func files(under root: URL, horizon: TimeInterval, matching: (String) -> Bool) -> [(url: URL, size: UInt64)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles]) else { return [] }
        let cutoff = Date().addingTimeInterval(-horizon)
        var files: [(URL, UInt64)] = []
        for case let url as URL in enumerator {
            guard matching(url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let size = values.fileSize, let modified = values.contentModificationDate, modified >= cutoff
            else { continue }
            files.append((url, UInt64(size)))
        }
        return files.sorted { $0.0.path < $1.0.path }
    }

    /// Runs `body` over every file that grew since its cursor, reporting overall progress.
    static func scan(files: [(url: URL, size: UInt64)], cursors: [String: FileCursor], progress: (Double) -> Void,
                     body: (URL, inout FileCursor, (UInt64) -> Void) -> Void) -> [String: FileCursor] {
        // A file Codex moved to another folder keeps its name and content: carry its cursor over,
        // or everything in it would be counted a second time.
        var byName: [String: FileCursor] = [:]
        for (path, cursor) in cursors { byName[(path as NSString).lastPathComponent] = cursor }
        func known(_ url: URL) -> FileCursor? { cursors[url.path] ?? byName[url.lastPathComponent] }
        var pending: UInt64 = 0
        for file in files {
            let offset = known(file.url)?.offset ?? 0
            if file.size > offset { pending += file.size - offset }
        }
        var done: UInt64 = 0
        var result: [String: FileCursor] = [:]
        withoutActuallyEscaping(progress) { report in
            for file in files {
                let path = file.url.path
                var cursor = known(file.url) ?? FileCursor(offset: 0, size: 0)
                if file.size < cursor.offset { cursor = FileCursor(offset: 0, size: 0) }
                if file.size > cursor.offset {
                    body(file.url, &cursor) { bytes in
                        done += bytes
                        if pending > 0 { report(min(1, Double(done) / Double(pending))) }
                    }
                }
                cursor.size = file.size
                result[path] = cursor
            }
        }
        return result
    }
}
