import Foundation

/// Every agent the app watches. Each one brings its own limits, history and tasks.
enum ProviderID: String, Codable, CaseIterable, Identifiable {
    case codex
    case claude
    /// Google Antigravity: only its limits (no history, tasks or hooks).
    case antigravity

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .antigravity: return "Antigravity"
        }
    }

    /// The agents Cooldown drives: setup, hooks, tasks, history.
    static let agents: [ProviderID] = [.codex, .claude]
    /// `--guard-test` only: which agents count as shown, whatever this Mac's settings say.
    @MainActor static var testShown: [ProviderID]?
    /// What the window and the menu bar show: the agents the person uses (not marked "I don't use
    /// it"), plus Antigravity once it is installed. Never empty: with everything hidden, both agents.
    @MainActor static var shown: [ProviderID] {
        if let testShown { return testShown }
        let used = agents.filter { !AgentSetup.shared.skipped.contains($0) }
        let all = used + (AntigravityLimits.installed ? [.antigravity] : [])
        return all.isEmpty ? agents : all
    }
}

enum WindowKind: String, Codable, CaseIterable {
    case session
    case weekly

    static func from(minutes: Int) -> WindowKind { minutes <= 24 * 60 ? .session : .weekly }

    var title: String { self == .session ? L("5 часов") : L("Неделя") }
    var defaultMinutes: Int { self == .session ? 300 : 10080 }
}

struct LimitWindow: Codable, Equatable {
    var kind: WindowKind
    var usedPercent: Double
    var durationMinutes: Int
    var resetsAt: Date
    /// Set for extra windows, e.g. Claude's separate weekly limit for one model family.
    var label: String? = nil

    var start: Date { resetsAt.addingTimeInterval(-Double(durationMinutes) * 60) }
    var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }

    /// Past the reset time the old numbers no longer apply: the window is full again.
    func isExpired(at now: Date) -> Bool { resetsAt <= now }

    func remaining(at now: Date) -> Double { isExpired(at: now) ? 100 : remainingPercent }
}

/// How a limit is shown: the share left (the default) or the share spent. The one place that
/// turns "left" into the shown number and its word, so menu bar, panel and texts can't drift.
/// Only for display: warnings, colours and thresholds always work on what is left.
enum LimitShown {
    /// The number to show for a window with `remaining` percent left.
    static func value(remaining: Double, used: Bool = Settings.limitsShowUsed) -> Double {
        let left = max(0, min(100, remaining))
        return used ? 100 - left : left
    }

    /// The word beside the number: "осталось" or "использовано".
    static func word(used: Bool = Settings.limitsShowUsed) -> String { used ? L("использовано") : L("осталось") }
}

struct LimitSnapshot: Codable, Equatable {
    var provider: ProviderID
    var plan: String?
    var session: LimitWindow?
    var weekly: LimitWindow?
    var extras: [LimitWindow] = []
    var resetCredits: Int? = nil
    var limitReached: Bool = false
    /// When the numbers were read at their source (may be earlier than when the app polled).
    var fetchedAt: Date
    /// Where the numbers came from, shown in small print.
    var source: String? = nil

    /// The lowest remaining share across the main windows, the number the menu bar shows.
    func lowestRemaining(at now: Date) -> Double? {
        [session?.remaining(at: now), weekly?.remaining(at: now)].compactMap { $0 }.min()
    }

    /// Read "in the future": the clock was set back since. Such a reading must not outrank fresh
    /// ones or count as fresh, or nothing new would be taken until the clock caught up.
    func isFutureDated(_ now: Date) -> Bool { fetchedAt.timeIntervalSince(now) > Self.clockSlack }

    /// How far ahead a source's clock may run before its reading counts as future-dated.
    static let clockSlack: TimeInterval = 120
}

// Lenient decoding: a field missing in a saved file (older or newer version) takes its default
// instead of failing the whole history. Extensions keep the memberwise initializers.
extension LimitWindow {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let minutes = try c.decodeIfPresent(Int.self, forKey: .durationMinutes)
        let kind = (try? c.decodeIfPresent(WindowKind.self, forKey: .kind)) ?? minutes.map(WindowKind.from(minutes:))
        guard let kind else { throw DecodingError.keyNotFound(CodingKeys.kind, .init(codingPath: c.codingPath, debugDescription: "no kind")) }
        self.kind = kind
        // No made-up share: a window without one is left out by the snapshot's lenient decoding.
        usedPercent = try c.decode(Double.self, forKey: .usedPercent)
        durationMinutes = minutes ?? kind.defaultMinutes
        resetsAt = try c.decode(Date.self, forKey: .resetsAt)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
    }
}

extension LimitSnapshot {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(ProviderID.self, forKey: .provider)
        fetchedAt = try c.decode(Date.self, forKey: .fetchedAt)
        plan = try? c.decodeIfPresent(String.self, forKey: .plan)
        session = try? c.decodeIfPresent(LimitWindow.self, forKey: .session)
        weekly = try? c.decodeIfPresent(LimitWindow.self, forKey: .weekly)
        extras = (try? c.decodeIfPresent(Lossy<LimitWindow>.self, forKey: .extras))?.items ?? []
        resetCredits = try? c.decodeIfPresent(Int.self, forKey: .resetCredits)
        limitReached = (try? c.decodeIfPresent(Bool.self, forKey: .limitReached)) ?? false
        source = try? c.decodeIfPresent(String.self, forKey: .source)
    }
}

extension TokenCounts {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = (try? c.decodeIfPresent(Int.self, forKey: .input)) ?? 0
        cached = (try? c.decodeIfPresent(Int.self, forKey: .cached)) ?? 0
        output = (try? c.decodeIfPresent(Int.self, forKey: .output)) ?? 0
        reasoning = (try? c.decodeIfPresent(Int.self, forKey: .reasoning)) ?? 0
    }
}

/// An array decoded element by element: one unreadable element (a window kind from a newer
/// version, say) is left out instead of failing the whole array.
struct Lossy<Element: Decodable>: Decodable {
    var items: [Element] = []

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            if let item = try? c.decode(Element.self) { items.append(item) } else if (try? c.decode(Skip.self)) == nil { break }
        }
    }

    /// Takes any value without looking at it, only to step past it.
    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }
}

/// One reading of a limit window at a moment in time: from a live poll or from session history.
struct LimitSample: Codable, Hashable {
    var t: Date
    var kind: WindowKind
    var used: Double
    var resetsAt: Date
}

struct TokenCounts: Codable, Hashable {
    var input = 0      // all input, cached included
    var cached = 0     // input read from cache
    var output = 0
    var reasoning = 0

    var total: Int { input + output }
    var freshInput: Int { max(0, input - cached) }
    var isZero: Bool { input == 0 && output == 0 }

    static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: a.input + b.input, cached: a.cached + b.cached,
                    output: a.output + b.output, reasoning: a.reasoning + b.reasoning)
    }

    static func - (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: max(0, a.input - b.input), cached: max(0, a.cached - b.cached),
                    output: max(0, a.output - b.output), reasoning: max(0, a.reasoning - b.reasoning))
    }
}

struct BucketKey: Hashable, Codable {
    var hour: Date
    var project: String   // working folder, as recorded by the agent
    var model: String
}

struct TokenBucket: Codable, Hashable {
    var key: BucketKey
    var counts: TokenCounts
}

enum Num {
    static func double(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plain = ISO8601DateFormatter()

    /// Seconds since 1970 (or milliseconds, recognised by size) or an ISO 8601 string.
    static func date(_ value: Any?) -> Date? {
        if let number = value as? NSNumber { return epoch(number.doubleValue) }
        guard let text = value as? String else { return nil }
        if let seconds = Double(text) { return epoch(seconds) }
        return fractional.date(from: text) ?? plain.date(from: text)
    }

    private static func epoch(_ value: Double) -> Date {
        Date(timeIntervalSince1970: value > 1e12 ? value / 1000 : value)
    }
}
